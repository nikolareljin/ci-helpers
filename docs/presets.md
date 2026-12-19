# Presets

Presets are reusable workflows that wrap `ci.yml` with sane defaults for
specific stacks or E2E tools, providing default values for common commands.

Every preset accepts and forwards the same **pass-through** inputs — `runner`,
`working_directory`, `concurrency_key`, `fetch_depth`, `submodules`, `cache` and
`timeout_minutes` — with the engine's own defaults, which
`scripts/check_engine_inputs.py` enforces on every commit. Beyond that set they
differ on purpose: `docker.yml` takes no lint, test or build command, the
database inputs exist only on `php.yml`, and every preset overrides the engine's
empty command defaults with something useful for its stack.

Related docs:

- [Reusable workflows](workflows.md)
- [Examples](examples.md)

Use a preset if you want a fast setup with minimal inputs, and override any
command or version as needed.

Most presets call `ci.yml` by relative path, so they run the `ci.yml` from the
same ref you pinned the preset to: pinning `node.yml@<tag>` pins the job it runs
as well.

Five do not, and run their own job instead. Four of them -- `laravel.yml`,
`django.yml`, `wp-phpunit.yml` and `wp-build.yml` -- drive a script-helpers
script; `shell.yml` runs shellcheck directly, because there is no wrapper worth
having around it. Each of the four drives a script-helpers script --
`ci_laravel.sh`, `ci_django.sh`, `ci_wp_phpunit.sh`, `ci_wp_build.sh` -- so the
same command runs in CI and on a laptop, and each starts whatever service it
needs itself rather than going through `ci.yml`'s `db_image`. One mechanism, not
two. They pin script-helpers by commit; `scripts/check_script_helpers_pins.sh`
refuses a tree where those pins and `vendor/script-helpers` disagree.

Composite actions have no same-commit `uses:` form, so the workflows that use
one (`gitleaks-scan.yml` with `gitleaks-scan`, `foxguard-scan.yml` with
`foxguard-scan`, `gitleaks-new-findings.yml`, `foxguard-new-findings.yml` and
`scan-new-findings.yml` with `gitleaks-diff` and `foxguard-diff`,
`tauri-release.yml` with `macos-sign` and `windows-sign`)
check the library out at `job.workflow_sha` into `.ci-helpers-actions` and
call the action from there.
Pinning those workflows pins the actions they run.

Concurrency: `ci.yml` cancels a superseded run in the same group. Without a
`concurrency_key`, the group is keyed on the caller workflow, the ref, the
working directory, the runner and the toolchain versions (`node_version`,
`java_version`, `dotnet_version`, `python_version`, `go_version`,
`flutter_version`/`flutter_channel`, `php_version`, `rust_toolchain`). Two jobs
in one workflow that share all of those still cancel each other; give each a
distinct `concurrency_key` (every preset passes it through).

The four presets that run their own job key their own group, and include the
database in it: two legs differing only in `db_image` would otherwise share a
group and the second would cancel the first.

## Shared inputs

These inputs mean the same thing on every preset that declares them. A preset
section below lists only what it adds or what it defaults differently.

Pass-through inputs, forwarded to the job as-is:

| Input | Type | Engine default | What it does |
|---|---|---|---|
| `runner` | string | `ubuntu-latest` (`ubuntu-24.04` with PHP, see below) | The `runs-on` label. |
| `working_directory` | string | `.` | Directory every command runs in. |
| `concurrency_key` | string | `""` | Overrides the computed concurrency group. |
| `fetch_depth` | number | `0` | Checkout depth. `0` is full history. |
| `submodules` | string | `false` | `false`, `true` or `recursive`. |
| `cache` | boolean | `true` | Dependency caching, detected from lockfiles. |
| `timeout_minutes` | number | `20` | Job timeout. |
| `run_audit` | boolean | `false` | Node, React, Python, Rust and PHP only: adds a dependency audit job. See [Dependency audit](#dependency-audit). |

Command inputs, run in this order when non-empty:

| Input | Runs |
|---|---|
| `install_command` | First, so lint and test do not each install. |
| `lint_command` | Linters and formatters. |
| `test_command` | Unit tests. |
| `build_command` | The build. |
| `docker_command` | A Docker build, after the build. |
| `e2e_command` | End-to-end tests, after Docker. |
| `extra_command` | Anything else, last. |

Toolchain inputs (`node_version`, `java_version`, `python_version`,
`go_version`, `php_version`, `rust_toolchain`, `rust_components`,
`dotnet_version`) select the version `ci.yml` installs. Their full description
is under [`ci.yml`](workflows.md#ciyml).

## Dependency audit

`node.yml`, `react.yml`, `python.yml`, `rust.yml` and `php.yml` take
`run_audit` (boolean, default `false`). With it set, a second job, `audit`,
calls the matching scan workflow with every stage but its audit turned off
(`php.yml` keeps the Composer install, since `composer audit` reads
`vendor/`):

| Preset | Calls | Auditor |
|---|---|---|
| `node.yml`, `react.yml` | `node-scan.yml` | `npm audit --audit-level=high` |
| `python.yml` | `python-scan.yml` | `pip-audit` through `pipx`, pinned by `PIP_AUDIT_VERSION`, on `requirements.txt` or `pyproject.toml` |
| `rust.yml` | `rust-scan.yml` | `cargo audit`, cargo-audit pinned by `CARGO_AUDIT_VERSION` |
| `php.yml` | `php-scan.yml` | `composer audit` |

The `audit` job asks for `contents: read`, the same as `ci`, so a caller
grants nothing new whether it sets `run_audit` or not. Each auditor fails on
any advisory it reports; only `npm audit` and `pnpm audit` (`pnpm-scan.yml`,
`audit_level`) take a threshold. To change the auditor's flags, call the scan
workflow directly and set its `audit_command`.

For one severity threshold across every auditor, SARIF in the Security tab,
or Bundler's `Gemfile.lock`, add
[`dependency-audit.yml`](workflows.md#dependency-audityml) as a sibling job; it
asks for `contents: read` only. `dependency-audit-sarif.yml` is the same audit
with the Security tab upload, and asks for `security-events: write`.
Or add [`trivy-scan.yml`](workflows.md#trivy-scanyml) as a sibling job. Trivy finds
every lockfile under `scan_path` itself; `severity` is the threshold and
`fail_on_findings` makes it fail the run. It needs `security-events: write`,
which is why it is not a `run_audit` job: a called workflow's permissions are
checked when the caller loads, before any `if:`, so a preset that nested it
would break every caller that grants `contents: read`.

```yaml
jobs:
  ci:
    uses: nikolareljin/ci-helpers/.github/workflows/node.yml@production
    with:
      run_audit: true
  deps:
    permissions:
      contents: read
      security-events: write
    uses: nikolareljin/ci-helpers/.github/workflows/trivy-scan.yml@production
    with:
      severity: CRITICAL,HIGH
      fail_on_findings: true
```

## Coverage upload

Workflows: `.github/workflows/node-coverage.yml`,
`.github/workflows/react-coverage.yml`,
`.github/workflows/python-coverage.yml`,
`.github/workflows/go-coverage.yml`, `.github/workflows/rust-coverage.yml`,
`.github/workflows/java-coverage.yml`,
`.github/workflows/csharp-coverage.yml`

Each is the language preset of the same name (`node.yml` for
`node-coverage.yml`) with the coverage reports of the test run sent to
Codecov. It takes the same inputs with the same defaults, plus:

- `coverage_files` (string, required) - the reports the commands write, relative to `working_directory`, one per line or comma-separated. Each is a path, not a glob, of letters, digits, `.`, `_`, `/` and `-`. At least one, at most 50

Secret, optional. Pass it by name, never with `secrets: inherit`:

- `codecov_token` - the repository upload token from Codecov. Unset or empty: nothing is uploaded and the run passes. A pull request from a fork and a Dependabot run get no secrets, so they take this path

Output: `coverage_uploaded` (`true` when Codecov took the upload, else
`false`).

To upload coverage, call `node-coverage.yml` where the workflow called
`node.yml`: `with:` stays as it is, plus `coverage_files`. The plain presets
have no coverage input. GitHub loads the workflow behind every job of a
called workflow before the run starts, skipped jobs included, so the
coverage jobs are in presets of their own and a caller of `node.yml` loads
none of them.

| Job | Holds | Does |
|---|---|---|
| `ci` | `contents: read`, no secret | Calls [`ci-coverage.yml`](workflows.md#ci-coverageyml): the same toolchain and the same command steps as `ci.yml`, then the reports named by `coverage_files` saved as an artifact for one day |
| `coverage` | `contents: read`; one step is handed `codecov_token` | Calls [`coverage-upload.yml`](workflows.md#coverage-uploadyml) with that artifact. It checks out nothing of the caller's and runs none of its code |

The token never reaches the job that runs the commands. The check is named
`ci / ci`, as with the plain preset, so a ruleset that requires it needs no
change. A preset with `run_audit` keeps its `audit` job, and
`csharp-coverage.yml` keeps the `project` check.

What differs from the plain preset:

- No dependency cache is restored. `cache` is accepted and not read. The
  `coverage` job holds a secret and sends what the `ci` job saved, and a
  job that feeds one restores no cache (see
  [Cache Trust](SECURITY.md#cache-trust)). Dependencies are downloaded on
  every run.
- A report that was not written fails the `ci` job, and so does a report
  that is a symlink, is reached through one, is empty, is over 100 MiB or
  resolves outside `working_directory`.
- The reports pass the publication check before they are uploaded as an
  artifact.
- `go-coverage.yml` refuses `modules`: the run fails before any command.
  Call it once per module, with `working_directory`.

The default commands write no coverage report. Set `test_command` to one
that does, and name the file it writes:

| Preset | A `test_command` that writes a report | `coverage_files` |
|---|---|---|
| `node-coverage.yml`, `react-coverage.yml` | `npm ci && node --test --experimental-test-coverage --test-reporter=lcov --test-reporter-destination=lcov.info` | `lcov.info` |
| `python-coverage.yml` | `pytest --cov --cov-report=xml` (with `pytest-cov`) | `coverage.xml` |
| `go-coverage.yml` | `go test -coverprofile=coverage.out ./...` | `coverage.out` |
| `rust-coverage.yml` | `cargo llvm-cov --lcov --output-path lcov.info` (with `cargo-llvm-cov`) | `lcov.info` |
| `java-coverage.yml` | `mvn -B verify` (with the JaCoCo plugin's `report` goal) | `target/site/jacoco/jacoco.xml` |
| `csharp-coverage.yml` | `dotnet test /p:CollectCoverage=true /p:CoverletOutputFormat=cobertura /p:CoverletOutput=./coverage.cobertura.xml` (with `coverlet.msbuild`) | the path of that file under the test project |

A tool that writes into a directory it names itself (a timestamp, a GUID)
needs a copy to a fixed path at the end of `test_command`: `coverage_files`
takes no glob.

Codecov matches a report to the repository by the paths inside it. With a
`working_directory` other than `.`, write the report with paths relative
to the repository root, or map them with `fixes` in `codecov.yml`.

```yaml
jobs:
  ci:
    permissions:
      contents: read
    uses: nikolareljin/ci-helpers/.github/workflows/python-coverage.yml@production
    with:
      test_command: "python -m pip install pytest pytest-cov && pytest --cov --cov-report=xml"
      coverage_files: coverage.xml
    secrets:
      codecov_token: ${{ secrets.CODECOV_TOKEN }}
```

## Shell

Workflow: `.github/workflows/shell.yml`

For a repository that is mostly Bash. shellcheck is the point; bats and a
formatter check are opt-in.

Defaults:

- `shellcheck_paths`: `scripts` -- directories are walked for `*.sh`, files taken as given
- `shellcheck_severity`: `warning`
- `bats_command`: empty (skipped)
- `format_command`: empty (skipped)
- `exclude_glob`: `*/script-helpers/*` -- vendored code you do not own; space-separated, several allowed
- `fail_on_findings`: `true`

`warning` rather than `error` or `info`. `error` alone almost never fires, so it
gates nothing; `info` includes `SC2086`, common enough to drown everything else.
`warning` is the line that catches real problems without burying them.

Two things are treated as failures rather than passes: a `shellcheck_paths` entry
that does not exist, and a path set that matches no `*.sh`. Both are the shape a
green run that checked nothing takes.

The number of files excluded is printed alongside the number checked: the
default can hide most of a tree, and a filter that size should not be
invisible. Set
`exclude_glob` to `""` to check everything. Patterns are matched against `./path`,
so `*/vendor/*` excludes a top-level `vendor/` as well as a nested one. Excluding
everything is an error, reported as that rather than as "no files found".

No entry in `shellcheck_paths` may contain a space: the list is space-separated,
and one that does is refused by name rather than silently skipped.

`shellcheck_command` replaces the whole invocation for a repository that has its
own wrapper. shellcheck and bats come from the runner's package manager, so no
tool version is pinned here.

## Node

Workflow: `.github/workflows/node.yml`

Defaults:

- `node_version`: `22`
- `install_command`: `""`
- `lint_command`: `npm ci && npm run --if-present lint`
- `test_command`: `npm ci && npm test`
- `build_command`: `npm run build`

The lint and test defaults each install, so a run on the defaults installs
twice — `npm ci` deletes `node_modules` and installs from the lockfile, so the
second is the whole install again. **To install once**, set it explicitly and
drop it from the commands:

```yaml
with:
  install_command: "npm ci"
  lint_command: "npm run --if-present lint"
  test_command: "npm test"
```

That is not the default because of what the callers do: three of the six
repositories on these presets override `lint_command` with their own
`npm ci && ...`, which an install step would turn into a third install, and one
drives pnpm through this preset, where a default `npm ci` fails for want of a
`package-lock.json`. Changing it is a change to make with those call sites in
hand, not a tidy-up.

`build_command` is not guarded by `--if-present`, unlike lint: a package that
builds and has lost its build script should fail rather than pass quietly. A
package that does not build sets `build_command: ""`.

Example:

```yaml
jobs:
  node:
    uses: nikolareljin/ci-helpers/.github/workflows/node.yml@production
    with:
      node_version: "22"
```

## React

Workflow: `.github/workflows/react.yml`

Defaults: identical to `preset-node`'s, including the double install and how
to avoid it.

That is deliberate: a React project needs nothing in CI that a Node project
does not, and this preset exists so a call site can say what the repository
*is* rather than what it runs. Keep the two in step — if one gains an input or
a default, the other should too. `node-refuses-what-it-must` in `self-test-web.yml`
fails the build if they drift.

Example:

```yaml
jobs:
  react:
    uses: nikolareljin/ci-helpers/.github/workflows/react.yml@production
    with:
      node_version: "22"
```

## Python

Workflow: `.github/workflows/python.yml`

Defaults:

- `python_version`: `3.13`
- `install_command`: `if [ -f requirements.txt ]; then python -m pip install -r requirements.txt; elif [ -f pyproject.toml ]; then python -m pip install .; fi`
- `lint_command`: `python -m pip install ruff && ruff check .`
- `test_command`: `python -m pip install pytest && python -m pytest`

Example:

```yaml
jobs:
  python:
    uses: nikolareljin/ci-helpers/.github/workflows/python.yml@production
    with:
      python_version: "3.13"
```

## PHP

Workflow: `.github/workflows/php.yml`

Defaults:

- `php_version`: `8.4`
- `node_version`: `""` (empty — set to e.g. `"22"` to install Node.js; also set `build_command` to run npm/yarn steps)
- `lint_command`: `composer install --no-interaction --prefer-dist && vendor/bin/phpcs --standard=PSR12 --extensions=php`
- `test_command`: `vendor/bin/phpunit`

PHP comes from apt through `scripts/setup_php.sh` in every preset that takes
`php_version` (this one, Laravel, Pimcore, the WordPress presets and the
generic `ci.yml`, `pr-gate.yml`, `deploy.yml` and `release-build.yml`); what
it installs, and that `php_version` must be `X.Y`, is under
[`php-scan.yml`](workflows.md#php-scanyml).
The PHP presets default `runner` to `ubuntu-24.04`, and the generic ones pick
it when `php_version` is set: the ondrej/php PPA has no suite for
`ubuntu-latest` (26.04) yet, so only 24.04 can install every version. Pass
`runner` to override. The default returns to `ubuntu-latest` when the PPA
ships a 26.04 suite.

`php.yml` is the only preset that forwards `ci.yml`'s database and environment
inputs: `db_image`, `db_env`, `db_ports`, `db_health_cmd`, `db_wait_seconds`
(default `60`) and `extra_env`, all empty by default. They work as described
under [`ci.yml`](workflows.md#ciyml). For example, MySQL for the tests:

```yaml
jobs:
  php:
    uses: nikolareljin/ci-helpers/.github/workflows/php.yml@production
    with:
      db_image: "mysql:8.0"
      db_env: |
        MYSQL_ROOT_PASSWORD=root
        MYSQL_DATABASE=app_test
      db_ports: "3306:3306"
      db_health_cmd: "mysqladmin ping -h 127.0.0.1 -proot"
      extra_env: |
        DB_HOST=127.0.0.1
        DB_PORT=3306
```

Example:

```yaml
jobs:
  php:
    uses: nikolareljin/ci-helpers/.github/workflows/php.yml@production
    with:
      php_version: "8.4"
```

## Pimcore

Workflow: `.github/workflows/pimcore.yml`

Runs PHPCS and PHPUnit for a Pimcore bundle **inside your own Docker Compose
stack**, so the checks run against a real PHP + MySQL environment rather than a
bare runner.

Defaults:

- `php_versions`: `'["8.3", "8.4"]'` — each version runs as its own matrix leg
- `php_version`: `""` — set it to test exactly one version; overrides `php_versions`
- `php_version_env`: `PHP_VERSION` — env var the version is exported as
- `compose_file`: `test/docker-compose.yml`
- `phpcs_command`: `vendor/bin/phpcs --standard=PSR12 --extensions=php src/`
- `phpunit_command`: `vendor/bin/phpunit --testdox`

Example:

```yaml
jobs:
  pimcore:
    uses: nikolareljin/ci-helpers/.github/workflows/pimcore.yml@production
    with:
      compose_file: docker-test/docker-compose.yml
```

### Choosing PHP versions

The preset tests **8.3 and 8.4** by default. Pass any JSON array to test
something else — the versions are not checked against an allow-list, so older
and newer lines both work:

```yaml
    with:
      php_versions: '["8.1", "8.2", "8.3", "8.4"]'
```

To test a single version, use `php_version`; it takes precedence, so you do not
need a one-element array:

```yaml
    with:
      php_version: "8.2"
```

The value must be a non-empty JSON array. Anything else fails the run rather
than expanding to an empty matrix, which would report as a skipped job and read
like a pass.

### Making the version reach your containers

Setting a version is only half of it. The checks run inside **your** compose
stack, which the workflow cannot see into, so the preset exports the selected
version into the environment — as `PHP_VERSION` unless you change
`php_version_env`. Your compose file has to consume it, or every matrix leg will
build the same image and the run will report version coverage it does not have.

```yaml
# docker-test/docker-compose.yml
services:
  php:
    build:
      context: ..
      dockerfile: docker-test/Dockerfile
      args:
        PHP_VERSION: ${PHP_VERSION:-8.3}
```

```dockerfile
# docker-test/Dockerfile
ARG PHP_VERSION=8.3
FROM php:${PHP_VERSION}-cli
```

Set `php_version_env: ""` to export nothing, if your stack pins its PHP version
some other way.

## Laravel

Workflow: `.github/workflows/laravel.yml`

Runs a Laravel application's lint, front-end build and tests. The tests go
through script-helpers'
[`ci_laravel.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_laravelsh),
which writes `.env`, generates `APP_KEY`, starts the database in Docker, runs
the migrations and then the tests. The same command runs on a laptop.

Order: `lint_command`, `build_command`, then `install_command`,
`migrate_command` and `test_command` inside the script.

Defaults:

- `php_version`: `8.4`
- `node_version`: `22` (empty skips Node setup)
- `lint_command`: `composer install --no-interaction --prefer-dist && vendor/bin/pint --test`
- `build_command`: `npm ci --include=optional && npm run build`
- `install_command`: `""` (the lint step already installs)
- `migrate_command`: `php artisan config:clear && php artisan migrate --force`
- `test_command`: `php artisan test`
- `db_image`: `mysql:8.0`, pinned by digest. Empty runs on SQLite with no container.
- `db_database`: `laravel_test`, `db_username`: `laravel`, `db_password`: `secret`
- `db_root_password`: `root`, `db_port`: `3306`, `db_wait_seconds`: `60`

The database credentials exist only inside the throwaway container. No secrets
are needed.

Example:

```yaml
jobs:
  laravel:
    uses: nikolareljin/ci-helpers/.github/workflows/laravel.yml@production
    with:
      php_version: "8.3"
```

For Postgres, pass a Postgres image; the script reads the engine from the image
name:

```yaml
    with:
      db_image: "postgres:16"
      db_port: "5432"
```

## Django

Workflow: `.github/workflows/django.yml`

Runs a Django project's lint and tests through script-helpers'
[`ci_django.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_djangosh).
The script starts the database in Docker, runs the migrations, fails on model
changes that have no migration, then runs the tests.

Order: `lint_command`, then `install_command`, `migrate_command`,
`makemigrations_command` and `test_command` inside the script.

Defaults:

- `python_version`: `3.12`
- `lint_command`: `""`
- `install_command`: `""`, which installs `requirements.txt` and then `requirements-dev.txt`, each when it exists
- `migrate_command`: `python manage.py migrate --noinput`
- `makemigrations_command`: `python manage.py makemigrations --check --dry-run --noinput` (empty skips the drift check)
- `test_command`: `python manage.py test --noinput`
- `settings_module`: `""` - `DJANGO_SETTINGS_MODULE` for every step
- `db_image`: `postgres:16`, pinned by digest. Empty runs on SQLite.
- `db_name`: `django`, `db_user`: `django`, `db_password`: `django`
- `db_root_password`: `root` (MySQL images only), `db_port`: `""` (the engine's port), `db_wait_seconds`: `60`

Example:

```yaml
jobs:
  django:
    uses: nikolareljin/ci-helpers/.github/workflows/django.yml@production
    with:
      python_version: "3.12"
      settings_module: mysite.settings_ci
      lint_command: "python -m pip install ruff && ruff check ."
```

## WordPress

Workflows: `.github/workflows/wp-phpunit.yml`,
`.github/workflows/wp-plugin-check.yml`, `.github/workflows/wp-build.yml`,
`.github/workflows/wp-dist-guard.yml`, `.github/workflows/wp-release-gate.yml`,
`.github/workflows/wp-pot.yml`, `.github/workflows/wp-release-zip.yml`,
`.github/workflows/wp-smoke.yml`, `.github/workflows/wp-org-deploy.yml`

Nine workflows cover a WordPress plugin. Use any of them alone.

| Workflow | Runs | script-helpers |
|---|---|---|
| [`wp-phpunit.yml`](workflows.md#wp-phpunityml) | The plugin's PHPUnit tests against the WordPress test library and a MySQL container | [`ci_wp_phpunit.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_phpunitsh) |
| [`wp-plugin-check.yml`](workflows.md#wp-plugin-checkyml) | WordPress Plugin Check (`wp plugin check`) in a Docker stack, optionally over a WordPress/PHP matrix; with `meta_check_script: default`, also the header, readme and license rules Plugin Check does not cover; with `check_block_asset_deps`, also that every block's scripts and styles are registered with their dependencies on each WordPress version | [`ci_wp_plugin_check.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_plugin_checksh), [`ci_wp_plugin_meta_check.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_plugin_meta_checksh), [`ci_wp_block_asset_deps.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_block_asset_depssh) |
| [`wp-build.yml`](workflows.md#wp-buildyml) | The release zip: production Composer dependencies, built assets, `.distignore` applied | [`ci_wp_build.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_buildsh) |
| [`wp-dist-guard.yml`](workflows.md#wp-dist-guardyml) | `wp-build.yml` with `verify_dist` on: the zip is checked, then uploaded with its manifest | [`ci_wp_verify_dist.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_verify_distsh) |
| [`wp-release-gate.yml`](workflows.md#wp-release-gateyml) | On a `release/X.Y.Z` pull request or a version tag: `Version:`, `Stable tag:`, the version constant, `package.json`, `composer.json` and the changelog entries all name that version | [`ci_wp_release_gate.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_release_gatesh) |
| [`wp-pot.yml`](workflows.md#wp-potyml) | On a push to the base branch: the POT is regenerated with stable headers and, when it changed, a pull request is opened with it | [`ci_wp_make_pot.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_make_potsh) |
| [`wp-release-zip.yml`](workflows.md#wp-release-zipyml) | On a release tag: `wp-build.yml` with `verify_dist` on, then the checked zip and its manifest attached to the GitHub Release as `<slug>.zip` and `<slug>-manifest.txt` | [`ci_wp_build.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_buildsh), [`ci_wp_verify_dist.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_verify_distsh) |
| [`wp-smoke.yml`](workflows.md#wp-smokeyml) | On the floor and the latest WordPress, in a Docker stack: the plugin activates, its pages answer 200 with nothing in `debug.log`, its REST namespaces answer, uninstall leaves nothing, and the same on multisite | [`ci_wp_smoke.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_smokesh) |
| [`wp-org-deploy.yml`](workflows.md#wp-org-deployyml) | On the release tag: the zip on the GitHub Release (`release_tag`), or one built here, is checked, then committed to the plugin's WordPress.org Subversion repository (`/trunk`, `/tags/<version>`, `/assets`); any other ref is a dry run | [`ci_wp_build.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_buildsh), [`ci_wp_verify_dist.sh`](https://nikolareljin.github.io/script-helpers/commands/#scriptsci_wp_verify_distsh) |

Each one runs the script-helpers script, so the same command runs on a laptop.
The commit of `wp-org-deploy.yml` is this repository's `scripts/wp_org_deploy.sh`.
[`php-scan.yml`](workflows.md#php-scanyml) also detects WordPress and adds a
`WordPress` PHPCS standard run and a WP-CLI scan. The
[`wp-plugin-check`](actions.md#wp-plugin-check) composite action runs Plugin
Check as a step in your own job.

What the plugin needs:

- `phpunit/phpunit` and `yoast/phpunit-polyfills` as dev dependencies, and a
  `tests/bootstrap.php` that loads the test library from `WP_TESTS_DIR`. The
  workflow provides the library; the plugin carries no `bin/install-wp-tests.sh`.
- A `Version:` header in the main plugin file, unless you pass `version`.
  `wp-build.yml` names the zip from it.
- For `wp-plugin-check.yml`, `wp_version` or `versions`, so the workflow
  generates the WordPress stack. Without either, it uses the compose file named
  by `compose_file` (default `test/docker-compose.yml`), which the plugin then
  carries.
- For `meta_check_script: default`, a `readme.txt` with Description,
  Installation and Changelog sections, and a header that agrees with it. See
  the [rules](workflows.md#default-meta-check).
- For `check_block_asset_deps`, the built block assets committed under
  `plugin_src`, and the lowest supported WordPress in `versions`. See
  [block asset dependencies](workflows.md#block-asset-dependencies).
- Optionally a `.distignore`. Without one, `wp-build.yml` applies a default
  exclude list and prints it.
- For `wp-dist-guard.yml`, a `readme.txt` whose `Stable tag:` equals the
  plugin file's `Version:`.
- For `wp-release-gate.yml`, a `CHANGELOG.md` with a `## [X.Y.Z]` heading and
  a readme with `= X.Y.Z =` under `== Changelog ==` and `== Upgrade Notice ==`,
  unless those rules are set to `off`.
- For `wp-pot.yml`, a `Text Domain:` equal to `slug`, and a calling job that
  grants `contents: write` and `pull-requests: write`.
- For `wp-org-deploy.yml`, a `Version:` equal to the release tag, the secrets
  `SVN_USERNAME` and `SVN_PASSWORD`, and a run on the tag.
- For `wp-release-zip.yml`, an existing release for `tag`, a run on that tag,
  and a calling job that grants `contents: write`.
- For `wp-smoke.yml`, `wp_floor_image` set to the WordPress the plugin names
  in `Requires at least`. The workflow writes the stack; the plugin carries no
  compose file for it.

Services: every database and WordPress container is started by the workflow
and removed afterwards (with `wp-plugin-check.yml`, unless `cleanup` is
`false`). The runner needs Docker, which `ubuntu-latest` has.
No secrets are needed. Attaching the zip to a release is the caller's step and
the only one that needs `contents: write`.

Example, with all three:

```yaml
name: WordPress
on:
  pull_request:
  push:
    branches: [main]
    tags: ["*"]

permissions:
  contents: read

jobs:
  tests:
    uses: nikolareljin/ci-helpers/.github/workflows/wp-phpunit.yml@production
    with:
      php_version: "8.3"
      wp_version: "latest"

  plugin-check:
    uses: nikolareljin/ci-helpers/.github/workflows/wp-plugin-check.yml@production
    with:
      plugin_slug: my-plugin
      versions: '[{"wp":"6.8","php":"8.1"},{"wp":"6.8","php":"8.3"}]'
      meta_check_script: default
      fail_on_findings: true

  build:
    needs: [tests, plugin-check]
    uses: nikolareljin/ci-helpers/.github/workflows/wp-build.yml@production
    with:
      slug: my-plugin

  release:
    if: startsWith(github.ref, 'refs/tags/')
    needs: build
    runs-on: ubuntu-latest
    permissions:
      contents: write
    steps:
      - uses: actions/download-artifact@v4
        with:
          name: wp-plugin-package
          path: dist
      - name: Attach the zip to the release
        env:
          GH_TOKEN: ${{ github.token }}
          TAG: ${{ github.ref_name }}
        run: gh release upload "$TAG" dist/*.zip --repo "$GITHUB_REPOSITORY" --clobber
```

## Go

Workflow: `.github/workflows/go.yml`

Defaults:

- `go_version`: `go.mod` (Go from `<working_directory>/go.mod`, its `toolchain` line when present; a version such as `1.26` overrides it, and is needed when that directory has no `go.mod`)
- `lint_command`: `test -z "$(gofmt -l .)" && go vet ./...`
- `test_command`: a script that runs `go mod download`, then
  `go test -race ./...` where the runner can build it (cgo on and a
  platform on Go's race list), else
  `go test ./...` with a notice. `go-pr-gate.yml` and `go-scan.yml` share
  this default.
- `build_command`: `go build ./...`
- `modules`: unset, meaning one module at `working_directory`

`-race` needs a C compiler, which Go looks for when it decides whether cgo is
on. Go documents its cost as 2-20x the run time and 5-10x the memory. Set
`test_command: "go mod download && go test ./..."` to turn it off.

Example:

```yaml
jobs:
  go:
    uses: nikolareljin/ci-helpers/.github/workflows/go.yml@production
```

### Several modules in one repository

`modules` takes a JSON array of directories relative to `working_directory` and
runs one leg per entry, so a repository with five `go.mod` files needs one
`uses:` block rather than five:

```yaml
jobs:
  go:
    uses: nikolareljin/ci-helpers/.github/workflows/go.yml@production
    with:
      modules: '["api", "worker", "tools/migrate"]'
```

Each leg's directory appears in its job name, and each runs the lint, test and
build commands in that directory.

A module holding `go.mod` and no packages is skipped rather than failed:
`go build ./...` tolerates it, but `go vet ./...` and `go test ./...` both exit
1 with "no packages to vet". The skip states its reason in the log and in the
job summary, and the predicate is `go list -e ./...`, which still lists a
package whose imports do not resolve -- so a module that is merely broken
cannot be mistaken for an empty one and passed.

Leave `modules` unset and nothing changes: the preset runs the single job it
always has, still called `ci`, so a ruleset requiring that check by name keeps
working.

The input is refused, rather than quietly expanded to nothing, when it is not a
non-empty JSON array, when an entry is absolute or contains `..`, or when two
entries name the same directory. An empty matrix would report as a skipped job,
and a skipped job reads like a pass.

### The pull request gate

Workflow: `.github/workflows/go-pr-gate.yml`

`go.yml` calls the CI engine. For a pull request gate, call `go-pr-gate.yml`,
which supplies the same defaults to `pr-gate.yml`:

```yaml
jobs:
  gate:
    uses: nikolareljin/ci-helpers/.github/workflows/go-pr-gate.yml@production
```

Without it, a Go repository calling `pr-gate.yml` directly has two bad options.
Name `go_version` and it is a local pin that drifts from the shared default;
name nothing and the gate's `Setup Go` step does not run at all, so the job
builds on whatever Go the runner image ships, with no module cache. A
repository in that state passes until the image moves.

The defaults are `go.yml`'s, identically, so a caller using both gets the same
toolchain on a push and on a pull request. `check_release_tag` and
`release_branch` are forwarded, so adopting the preset does not cost access to
the gate's own inputs.

It takes no `modules` input. `go.yml` fans out over several `go.mod` files; the
pull request gate does not, so a repository with several modules gets one leg
here. Such a repository can call `go.yml` on `pull_request` instead, which is
what the multi-module pilot does.

## Java

Workflow: `.github/workflows/java.yml`

Defaults:

- `java_version`: `17`
- `lint_command`: `""`
- `test_command`: `mvn -B test`
- `build_command`: `mvn -B package`

Lint is opt-in. `mvn -B -DskipTests checkstyle:check` is not a safe default:
it resolves the checkstyle plugin whether or not the project configures it and
then applies Sun's rules. On a conventional two-file project that is
**12 violations** and a red build on correct code.

A project with a ruleset asks for it:

```yaml
with:
  lint_command: "mvn -B -DskipTests checkstyle:check"
```

Example:

```yaml
jobs:
  java:
    uses: nikolareljin/ci-helpers/.github/workflows/java.yml@production
    with:
      java_version: "17"
```

## Several versions at once

`node.yml`, `python.yml`, `go.yml` and `java.yml` each test one version.
[`matrix-ci.yml`](workflows.md#matrix-ciyml) runs one of them once per version,
in parallel, and by default over every version that is not end-of-life
upstream:

```yaml
jobs:
  node-matrix:
    uses: nikolareljin/ci-helpers/.github/workflows/matrix-ci.yml@production
    with:
      language: node
      # Omit to run every non-EOL version (toolchain-pins.env).
      versions: '["22", "24"]'
      fail_fast: false
```

Command inputs left empty keep the preset's defaults listed above.

## Java (Gradle)

Workflow: `.github/workflows/java-gradle.yml`

Defaults:

- `java_version`: `17`
- `lint_command`: `./gradlew check -x test`
- `test_command`: `./gradlew test`
- `build_command`: `./gradlew build`

Example:

```yaml
jobs:
  java_gradle:
    uses: nikolareljin/ci-helpers/.github/workflows/java-gradle.yml@production
    with:
      java_version: "17"
```

## Kotlin (Gradle/Android)

Workflow: `.github/workflows/kotlin.yml`

Defaults:

- `java_version`: `17`
- `lint_command`: `./gradlew check -x test`
- `test_command`: `./gradlew test`
- `build_command`: `./gradlew build`
- `timeout_minutes`: `20` (passed through to `ci.yml`)

The defaults are the tasks a Kotlin/JVM project has. `./gradlew lint` and
`./gradlew assembleDebug` come from the **Android** Gradle plugin; on a plain
Kotlin/JVM project Gradle answers `Task 'lint' not found in root project`.

An Android app passes its own:

```yaml
with:
  lint_command: "./gradlew lintDebug"
  test_command: "./gradlew testDebugUnitTest"
  build_command: "./gradlew assembleDebug"
```

Example:

```yaml
jobs:
  kotlin:
    uses: nikolareljin/ci-helpers/.github/workflows/kotlin.yml@production
    with:
      java_version: "17"
```

In an Android project, `./gradlew test` may be a no-op or run a broader set of
variant tests than the gate needs. Use `testDebugUnitTest` when the CI gate must
run the debug unit tests explicitly:

```yaml
    with:
      java_version: "17"
      lint_command: "./gradlew lintDebug"
      test_command: "./gradlew testDebugUnitTest"
```

On a private repo, consider running none of this on a server. See
[private-repo-ci-strategy.md](private-repo-ci-strategy.md): `script-helpers`
ships a local Gradle runner that accepts explicit variant-qualified task names.

## Rust

Workflow: `.github/workflows/rust.yml`

Defaults:

- `rust_toolchain`: `stable`
- `test_command`: `cargo test --verbose`
- `build_command`: `cargo build --verbose`

Example:

```yaml
jobs:
  rust:
    uses: nikolareljin/ci-helpers/.github/workflows/rust.yml@production
    with:
      rust_toolchain: "stable"
```

## C#

Workflow: `.github/workflows/csharp.yml`

Defaults:

- `dotnet_version`: `8.0.x`
- `project`: `""` — project or solution to restore, build, test and format, relative to `working_directory`. Passed to the default commands; ignored if you override a command.
- `lint_command`: `dotnet format --verify-no-changes` (the SDK built-in). `""` disables the stage, as elsewhere.

With `project` set and the commands left at their defaults, the project is passed to each: `dotnet format "<project>" --verify-no-changes`, `dotnet restore "<project>" && dotnet test "<project>"`, and so on. Override a command and `project` is not woven into it — your command is used exactly as given.

**Pass `project` unless the directory holds exactly one project or solution.** A directory with both a `.sln` and a `.csproj` fails a bare `dotnet build` with `MSB1011`, and a project in a subdirectory fails with `MSB1003`. The `.sln`/`.csproj` case is subtler than it looks: it only fails when the two base names *differ*. `App.sln` beside `App.csproj` is picked silently, while `Solution.sln` beside `App.csproj` is refused — so a repository can appear fine until it renames something.

`project` is validated before use: letters, digits, dot, underscore, slash, dash and space; no leading or trailing space; and it may not begin with `-`, which `dotnet` would read as a flag rather than a path. This is for legibility, not security — the command inputs beside it are arbitrary shell by contract.

- `test_command`: `dotnet restore && dotnet test`
- `build_command`: `dotnet restore && dotnet build -c Release`

Example:

```yaml
jobs:
  csharp:
    uses: nikolareljin/ci-helpers/.github/workflows/csharp.yml@production
    with:
      dotnet_version: "8.0.x"
```

### Windows-only targets

`runner` defaults to `ubuntu-latest`. A project whose target framework is
Windows-only — `net8.0-windows`, `net48`, anything with `UseWindowsForms` or
`UseWPF` — cannot build there at all: the Windows Desktop targeting pack is
absent and the SDK refuses the build rather than producing something broken.

```yaml
jobs:
  csharp:
    uses: nikolareljin/ci-helpers/.github/workflows/csharp.yml@production
    with:
      runner: windows-latest
      project: WindowsApp.csproj
```

Both directions are covered by a self-test leg: `tests/fixtures/csharp-windows`
builds on `windows-latest` and is refused on Linux with a message naming the
platform. The second leg is the one that matters — a runner input exercised
only on the runner it already worked on proves nothing.

## Godot

Workflow: `.github/workflows/godot.yml`

Defaults:

- `godot_version`: `4.3.0`
- `godot_use_dotnet`: `false`
- `lint_command`: imports the project and fails on anything the import logged
- `test_command`: none — it fails and tells you to set one, for the reason below

Example:

```yaml
jobs:
  godot:
    uses: nikolareljin/ci-helpers/.github/workflows/godot.yml@production
    with:
      godot_version: "4.3.0"
      test_command: ./dev test
```

### Write the version with three parts

`scripts/setup_godot.sh` reads `godot_version` as a full version, as the action
it replaced did. `project.godot` records a two-part one, and copying it across
is refused with `write 4.3.0, not 4.3` **before any download**. Write `4.3.0`.

### Only a pinned release installs

The editor comes from the official release archive on
`github.com/godotengine/godot-builds`, downloaded by the library's script from
a checkout of this library at the workflow's commit, and extracted only after
its sha256 matches the pin in the library's `toolchain-pins.env`. The pinned
releases are `4.3.0` (the default) and `4.7.2`, each in the GDScript and .NET
variants for Linux x86_64, macOS and Windows x64. Any other `godot_version`
fails at `Setup Godot` naming the pinned releases; a new release reaches
callers through a release of this library that adds its digests. With `cache`
on, the downloaded archive is cached (restored before the step, saved right
after it) and checked against the pin again on every run; the editor is
extracted fresh from it each time. No export templates are installed.

### Import before anything else

Godot resolves `class_name` types through
`.godot/global_script_class_cache.cfg`, which is produced by importing the
project and is not in version control. Every CI run starts without it, so until
the project is imported every `class_name` is "not declared in the current
scope": scripts referencing one fail to parse, `preload()` returns an invalid
script, and `.tres` files load as a bare `Resource`. The default
`lint_command` is that import, and it doubles as the parse gate.

**But the import cannot be trusted to fail.** Measured on 4.3: a project
containing a script with a syntax error imports, prints
`SCRIPT ERROR: Parse Error`, and **exits 0**. So a bare
`godot --headless --import` is a lint step that can never fail — which is the
obvious thing to write, and wrong. The default here reads the import log and
fails on what is in it. If you override `lint_command`, keep that property.

### An error during a run never reaches the exit status

This is the one that matters, and it is narrower than "Godot always exits 0" —
measured on 4.3:

| What went wrong | `godot --headless --script ...` exits |
|---|---|
| The script fails to parse or load (an unresolved `class_name`, a syntax error) | **1** |
| The engine prints `ERROR:` *while the script runs* (`push_error`, a bad format string, a failed resource load) | **0** |
| `--import` over a project whose scripts do not parse | **0** |

So the exit status catches the loud failures and misses the quiet ones — which
are exactly what a test suite is for. There is no honest default test command,
which is why the preset's default fails and asks for one. Put the check in your repository next to your tests, so it runs the
same way locally, and pass it as `test_command`:

```bash
#!/usr/bin/env bash
set -uo pipefail

log="$(mktemp)"
godot --headless --import                     # build the class cache first

godot --headless --script res://tests/TestRunner.gd 2>&1 | tee "$log"

# Fail on anything Godot printed as an error, minus the one line --headless
# always prints: the dummy renderer reports `Parameter "m" is null` for every
# mesh it cannot realise, which says nothing about your project.
if grep -nE "ERROR:|Failed to load|Parse Error" "$log" | grep -vE 'Parameter "m" is null'; then
  echo "Godot printed the errors above and still exited 0." >&2
  exit 1
fi

# "No errors" is not "the tests ran" — a runner that dies quietly prints
# nothing and still exits 0. Require the completion line it is supposed to
# print.
grep -q "all tests passed" "$log" || { echo "The runner never reported success." >&2; exit 1; }
```

Note the direction of that error check: it lists what is known to be
**harmless** and fails on everything else. An allowlist of error strings to
look for is the tempting shape and it is the wrong one — it ignores any kind
nobody thought of, and a format string with more placeholders than arguments
(Godot reports `ERROR: a number is required`) reached a physical device that
way while CI reported success.

## Unity

Workflow: `.github/workflows/unity.yml`

Separate from the C# preset on purpose. Unity needs licence activation against
Unity's servers, a cold `Library` import on every run, and a macOS runner for
an iOS export. An editor run takes minutes where `dotnet build` takes seconds.
The `Library` folder is not cached: the test job holds the licence secrets,
and `Library/ScriptAssemblies` is code the editor loads, so a restored entry
would be whatever the run that owned the key first left there (see
[Cache trust](SECURITY.md#cache-trust)).

**A .NET test harness that lives outside the asset tree keeps using `csharp.yml`.**
That harness exists so some tests run on a Linux runner without the editor; this
preset is for the tests that need the editor.

### It does nothing until you arm it

Set the repository variable `UNITY_CI` to `true`. Anything else, unset included,
and the workflow reports that it is not armed and stops — no checkout, no editor,
nothing billed.

It is a variable rather than an input so that arming it is a deliberate act in the
repository's settings, visible to anyone with access, rather than a line in a
workflow file that a merge can introduce. The `enabled` input exists for one
case: a caller passes `${{ vars.UNITY_CI }}` through it explicitly. Empty reads
the same variable here.

```yaml
jobs:
  unity:
    uses: nikolareljin/ci-helpers/.github/workflows/unity.yml@production
    with:
      project_path: game
      test_mode: editmode
    secrets:
      UNITY_LICENSE: ${{ secrets.UNITY_LICENSE }}
      UNITY_EMAIL: ${{ secrets.UNITY_EMAIL }}
      UNITY_PASSWORD: ${{ secrets.UNITY_PASSWORD }}
```

### Licence

Either a Personal licence or a serial, plus the account credentials in both cases:

| secret | for |
|---|---|
| `UNITY_LICENSE` | the contents of the `.ulf` file — activate once locally, paste the whole file |
| `UNITY_SERIAL` | a Plus or Pro serial, instead of `UNITY_LICENSE` |
| `UNITY_EMAIL`, `UNITY_PASSWORD` | the Unity account, needed with either kind |

Credentials are checked by the gate job, in seconds, before a runner starts. The
editor otherwise discovers a missing licence several minutes into a billed run and
reports it as a missing file rather than a missing secret.

The secrets reach the editor's container as `--env NAME`: docker reads the value
from the step's environment, and no value is in an argument of the `docker run`
the log shows. A Personal `.ulf` is turned into its serial by the script, as the
action did. The activation log stays inside the container and is printed only when
activation fails, with the serial, user and password replaced by `***`. A separate
step returns the licence after the tests, whatever they did, first removing a
test container that a cancelled or timed-out step left running. The containers
run with `no-new-privileges`, without the `NET_RAW`, `MKNOD`, `SYS_CHROOT`,
`SETFCAP` and `AUDIT_WRITE` capabilities, and with no docker socket or host
network.

### The editor image

The tests run in `docker.io/unityci/editor` at the tag the replaced action built
for a Linux runner, `ubuntu-<version>-linux-il2cpp-3`, pinned by index digest in
this library's `toolchain-pins.env`, one line per editor version:

```
UNITY_EDITOR_IMAGE_6000_0_23f1=docker.io/unityci/editor:ubuntu-6000.0.23f1-linux-il2cpp-3@sha256:...
```

A project on a version with no line fails at `Run Unity tests`, before anything
is pulled or billed, with the command that resolves the digest and the line to
add here in a pull request. The runner must be Linux with docker; a macOS
`runner` is refused by the same step.

The container sees `project_path`, the artifacts directory and `CodeCoverage`,
each at its workspace path, and nothing else: a package the manifest references
by a `file:` path outside `project_path` is not visible to the editor. A path
with a symlink in any component is refused, so the project's tree cannot point
the mount elsewhere. This library's own scripts run from a copy outside
the workspace, its files read-only, that is never mounted, and each step that runs one first
hashes the copy again and stops on a mismatch.

### Defaults

- `test_mode`: `editmode` — `all`, `editmode` or `playmode`; anything else is refused
- `unity_version`: `auto`, read from `ProjectSettings/ProjectVersion.txt`
- `cache`: `false`, no effect; kept so callers keep parsing, and `true` logs a warning annotation. `Library` is not cached
- `fetch_depth`: `1`, not `0` — nothing here reads history and these repositories are large
- `timeout_minutes`: `60`, not `20` — a cold `Library` import can take most of it
- `runner`: `ubuntu-latest`; the editor runs in a container, so the runner must be Linux with docker
- `lfs`: `true` - check out Git LFS objects; a missing object fails deep inside the import otherwise
- `artifact_name`: `unity-test-results`
- `enabled`: `""`, which reads `vars.UNITY_CI`

### What is and is not tested here

The gate is covered by a self-test leg: it refuses an unknown `test_mode`, an
absolute or `..`-containing `project_path`, and being armed without a usable
licence; and it stays off, without asking for any credential, when `UNITY_CI` is
unset.

The script behind the test job, `scripts/unity_test.sh`, is driven against a
stub docker: the image it names is the digest pinned for the project's version,
the licence secrets cross by name with no value in an argument, an unpinned
version is refused with the line to add, and the container script's editor
command lines are driven against a stub editor.

The editor itself is not exercised, because this repository holds no Unity
licence, there is no licence that activates without a credential, and an editor
run bills by the minute. Treat the first run on a real project as the first proof
that the editor accepts the blank project, the serial and the test arguments.

Results are NUnit XML, `<artifacts>/<mode>-results.xml`, summarised on the job
summary page; a failing test fails the `Run Unity tests` step with the editor's
exit code 2, with the results still uploaded.

## Go scan

Workflow: `.github/workflows/go-scan.yml`

Defaults:

- `go_version`: `go.mod` (Go from `<working_directory>/go.mod`, its `toolchain` line when present; a version such as `1.26` overrides it, and is needed when that directory has no `go.mod`)
- `govulncheck_version`: `v1.7.0`
- `vulncheck`: `false`

```yaml
jobs:
  scan:
    uses: nikolareljin/ci-helpers/.github/workflows/go-scan.yml@production
    with:
      vulncheck: true
```

`gosec` is a static analyser: it reads this repository's own code. It is not a
dependency audit and says nothing about a known advisory in a module you import.
`govulncheck` is that audit, and it reports only advisories reachable from your
code, so importing a vulnerable module without calling into it is not flagged.

It is **off by default**. On by default, it would fail a repository that
changed nothing on the day an advisory is published.

`govulncheck` is built with the module's Go, so it can load the module's
code: a binary built with an older Go fails with `package requires newer Go
version`. When the module's Go is older than 1.25.0, the floor `govulncheck`
v1.7.0 declares, the install runs with `GOTOOLCHAIN=go1.25.0`, and Go fetches
1.25.0 from the module proxy, checked against the checksum database. A
`govulncheck_version` that needs a newer Go fails on such modules until the
`floor` in the step is raised with it.

`govulncheck_version` is pinned and validated as `vX.Y.Z`. A floating `@latest`
would change the gate's behaviour without a change here, and a new advisory
class would turn every consumer red on a day nobody released anything.

govulncheck exits **3** when it finds something, not 1. The step relies on
non-zero rather than a specific code.

## Docker

Workflow: `.github/workflows/docker.yml`

Defaults:

- `docker_command`: `docker build .`

Example:

```yaml
jobs:
  docker:
    uses: nikolareljin/ci-helpers/.github/workflows/docker.yml@production
    with:
      docker_command: "docker build -t myapp:ci ."
```

## pnpm

Workflow: `.github/workflows/pnpm.yml`

Defaults:

- `node_version`: `22`
- `pnpm_version`: `latest`
- `lint_command`: `pnpm run --if-present lint`
- `test_command`: `pnpm run test`
- `build_command`: `pnpm run build`

Dependencies are installed once, by the preset itself, with
`pnpm install --frozen-lockfile`, and `pnpm-lock.yaml` must be committed and in
step with `package.json`.

A repository without one does not reach the install: the cache step goes first
and stops there,

```
Dependencies lock file is not found in /home/runner/work/<repo>/<repo>.
Supported file patterns: pnpm-lock.yaml
```

and had it got that far, `pnpm install --frozen-lockfile` would refuse in its
own words:

```
ERR_PNPM_NO_LOCKFILE  Run `pnpm install` without --frozen-lockfile to create one.
```

Both are the right answer for CI: an install that quietly writes a lockfile is
an install that can drift from what was reviewed.

The cache is keyed on `${{ inputs.working_directory }}/pnpm-lock.yaml`, so a
package inside a monorepo caches on its own lockfile. Keyed at the repository
root -- which is `setup-node`'s default -- every such consumer fails at that
same step.

pnpm itself comes from corepack, which ships with Node, through
`scripts/setup_pnpm.sh`, which the job checks out from this library at the
workflow's own commit; no third-party action. The version is `pnpm_version`
when set (a version, a range such as `^9`, or `latest`); otherwise the root
`package.json`'s `devEngines.packageManager` (name `pnpm`), then its
`packageManager` field `pnpm@<version>[+<hash>]`; none of the three refuses.
`pnpm_version` and a `packageManager` that name different versions refuse too,
as before: a repository with `packageManager` must pass that same version in
`pnpm_version` or leave `pnpm_version` empty. A `packageManager` hash goes to
corepack as written, and corepack refuses the download when the release does
not match it. The same step serves `pnpm-scan.yml`, `pnpm-cypress.yml`,
`pnpm-playwright.yml`, `pnpm-pages.yml` and, from `package.json` only,
`cloudflare-build.yml` and the `build` job of `cloudflare-deploy.yml` with
`package_manager: pnpm`.

Optional test result upload:

- `upload_test_results`: `false` — set to `true` to upload the JUnit XML as an artifact and write a test summary (totals and failures) to the job summary
- `test_results_path`: `test-results/**/*.xml` — glob for JUnit files; configure your test runner to emit XML here
- `artifact_suffix`: `""`: appended to the `junit-xml-pnpm` artifact name and the `Tests` heading of the job summary; set to e.g. `-node20` when invoking this preset multiple times in a matrix to avoid name collisions

Notes:

- Works with Turborepo monorepos — `pnpm run test` can delegate to `turbo run test`.
- To get a test summary (totals and failures from the JUnit XML) on the job's summary page, set `upload_test_results: true`
  and configure Vitest to emit JUnit XML:

  ```ts
  // vitest.config.ts
  export default defineConfig({
    test: {
      reporters: ['default', 'junit'],
      outputFile: { junit: 'test-results/results.xml' },
    },
  })
  ```

Example:

```yaml
jobs:
  ci:
    uses: nikolareljin/ci-helpers/.github/workflows/pnpm.yml@production
    with:
      node_version: "22"
      upload_test_results: true
```

## pnpm + Playwright

Workflow: `.github/workflows/pnpm-playwright.yml`

Defaults:

- `node_version`: `22`
- `pnpm_version`: `latest`
- `lint_command`: `""` — lint is disabled by default; set to e.g. `pnpm run lint` to enable
- `test_command`: `pnpm run test`
- `build_command`: `pnpm run build`
- `e2e_command`: `pnpm exec playwright install --with-deps && pnpm dlx start-server-and-test 'pnpm run preview' http://localhost:4173 'pnpm exec playwright test'`
- `upload_playwright_report`: `true` — uploads `playwright-report/` as an artifact on every run
- `playwright_report_path`: `playwright-report/`

Optional test result upload:

- `upload_test_results`: `false` — set to `true` to upload the JUnit XML as an artifact and write a test summary (totals and failures) to the job summary
- `test_results_path`: `test-results/**/*.xml` — glob for Playwright JUnit output
- `artifact_suffix`: `""` — appended to `playwright-report`, `junit-xml-playwright`, and the `Tests` check name; use in a matrix to avoid collisions

Notes:

- Use for pnpm monorepos. Playwright browsers are installed as part of `e2e_command`.
- Override `e2e_command` to change the preview server command or port.
- For a Turborepo monorepo where the demo app is a workspace, use e.g.
  `pnpm run preview` or `pnpm --filter demo preview`.

Example:

```yaml
jobs:
  e2e:
    uses: nikolareljin/ci-helpers/.github/workflows/pnpm-playwright.yml@production
    with:
      node_version: "22"
      e2e_command: "pnpm exec playwright install --with-deps && pnpm dlx start-server-and-test 'pnpm --filter demo preview' http://localhost:4173 'pnpm exec playwright test'"
```

## Pages (any static site)

Workflow: `.github/workflows/pages.yml`

Builds a static site with whatever generator the repository uses and deploys it
to GitHub Pages. Stack-agnostic: MkDocs, Sphinx, Hugo, Astro, or a plain
`cp -r`. Use `pnpm-pages.yml` instead when you need pnpm-workspace installs or a
Playwright capture step.

Requires `pages: write` and `id-token: write` in the caller **even on runs where
`deploy` is false** — GitHub validates a reusable workflow's declared
permissions when the run starts, before any job-level `if:` is evaluated, so a
caller granting less fails the whole run with `startup_failure`.

That matters on pull requests, where the build runs third-party code (pip, npm
postinstall, generator plugins) while those write scopes are live and nothing is
being published. If you would rather not grant them there, call
`pages-build.yml` and `pages-deploy.yml` as two jobs instead — see
[Pages, split](#pages-split) below. `pages.yml` remains the simpler choice for a
repository that publishes from every event it builds on.

Defaults:

- `runner`: `ubuntu-latest`
- `working_directory`: `.`
- `concurrency_key`: `""` — defaults to `github.ref`. Every deployment to a ref
  is serialised, because Pages hosts one site per repository and two racing
  deploys decide the published content by whichever finishes last. Set this only
  when two workflows genuinely publish different things
- `fetch_depth`: `0` — full history, which generators reading git dates or tags
  need (`mkdocs-git-revision-date`, Hugo `.Lastmod`); set `1` when nothing does
- `python_version`: `""` — set to install Python before building
- `node_version`: `""` — set to install Node before building
- `requirements_file`: `""` — a pip requirements file relative to
  `working_directory`; when set and `install_command` is empty it is installed
  for you, with no pip cache: `pages.yml` deploys what this job builds
- `install_command`: `""` — overrides the `requirements_file` install
- `build_command`: `""` — the command that writes the site into `pages_path`.
  Leave it empty to publish a directory already committed to the repository: a
  plain HTML site needs no toolchain and no placeholder command
- `require_entry_file`: `true` — fail when `pages_path` has no `index.html` or
  `index.htm` at its root. A site without one deploys successfully and then
  serves 404 at its own address. Set `false` when publishing assets that are
  only ever linked to directly
- `artifact_retention_days`: `1` — how long the Pages artifact is kept. It
  exists to hand the site to the deploy job; keeping build output longer stores
  content nobody reads
- `pages_path`: `site` — directory uploaded to Pages, relative to
  `working_directory`. Absolute paths and any `..` segment are refused. The
  root of `working_directory` is allowed — a repository whose root is the site
  is a normal Pages layout — but warns, because "everything here" is rarely
  what someone means to publish. `upload-pages-artifact` excludes `.git`,
  `.github` and dotfiles; it does not exclude source
- `deploy`: `true` — set `false` to build without publishing
- `timeout_minutes`: `20`

Output: `page_url`, the published address. Empty when `deploy` is `false`.

The build fails if `pages_path` is missing, or contains no files by the time
the site is uploaded — a tree of empty directories is not a site — whether a generator ran and produced nothing, or a deploy-only call
points at a directory that is not there. That check is why `build_command` does
not need to be mandatory: an empty site cannot replace a working one on a green
run either way. `require_entry_file` extends the same idea one step — a
directory full of files with no entry document publishes cleanly and then serves
404 to every visitor.

`working_directory` gets the same treatment: relative, no climbing out of the
checkout, and it must exist. A path that does not exist otherwise fails several
steps later with a message about whichever command happened to run first. Both
inputs are caller-defined workflow configuration, at the same trust level as the
workflow file — these guards catch a typo, not an attacker.

`actions/configure-pages` runs before the build on deploying runs, so a
generator that needs the site's own address can read it:

| Variable | Example |
|---|---|
| `PAGES_BASE_URL` | `https://owner.github.io/repo` |
| `PAGES_ORIGIN` | `https://owner.github.io` |
| `PAGES_HOST` | `owner.github.io` |

```yaml
with:
  build_command: "hugo --baseURL \"$PAGES_BASE_URL\""
```

They are empty when `deploy` is `false`: a repository validating its site on
pull requests before ever enabling Pages should fail on its own site, not on the
Pages API. The repository must have **Settings → Pages → Source: GitHub
Actions** for a deploying run to succeed.

**Do not set a `pages-*` concurrency group in the caller.** This preset's own
group is `ci-helpers-pages-<key>`. A caller whose group name collides with the
called workflow's own group leaves the called jobs queued behind the run that
started them — the run waits for a slot it is itself holding. If you are
migrating a hand-rolled Pages workflow, delete its `concurrency:` block; this
preset already serialises deployments.

Example (MkDocs — build on every pull request, publish only from `main`):

```yaml
name: Docs
on:
  push:
    branches: [main]
    paths: [docs/**, mkdocs.yml, requirements-docs.txt]
  pull_request:
    paths: [docs/**, mkdocs.yml, requirements-docs.txt]

permissions:
  contents: read
  pages: write
  id-token: write

jobs:
  pages:
    uses: nikolareljin/ci-helpers/.github/workflows/pages.yml@production
    permissions:
      contents: read
      pages: write
      id-token: write
    with:
      python_version: "3.12"
      requirements_file: "requirements-docs.txt"
      build_command: "mkdocs build --strict"
      pages_path: "site"
      deploy: ${{ github.event_name != 'pull_request' }}
```

Example (publish a directory already in the repository — no build, no toolchain):

```yaml
jobs:
  pages:
    uses: nikolareljin/ci-helpers/.github/workflows/pages.yml@production
    permissions:
      contents: read
      pages: write
      id-token: write
    with:
      pages_path: "site"
```

Example (a Node generator):

```yaml
jobs:
  pages:
    uses: nikolareljin/ci-helpers/.github/workflows/pages.yml@production
    permissions:
      contents: read
      pages: write
      id-token: write
    with:
      node_version: "22"
      install_command: "npm ci"
      build_command: "npm run build"
      pages_path: "dist"
```

## Pages, split

Workflows: `.github/workflows/pages-build.yml` and
`.github/workflows/pages-deploy.yml`

The same publisher as `pages.yml`, in two callable halves. Reach for it when a
repository builds its site on pull requests and publishes only from its default
branch, and you do not want the pull-request build holding deploy-capable
scopes. `pages.yml` calls these two internally, so behaviour is identical — the
only difference is which permissions the caller has to grant on which event.

Minimum grants, both measured against a real run rather than inferred:

| Job | Grant | Measured |
| --- | --- | --- |
| `pages-build.yml` | `contents: read` + `pages: read` | succeeds |
| `pages-build.yml` | `contents: read` alone | `startup_failure` — `pages: read` is genuinely required |
| `pages-deploy.yml` | `pages: write` + `id-token: write` | succeeds |

`pages-build.yml` takes every input `pages.yml` does except `deploy` and
`concurrency_key` (`runner`, `working_directory`, `fetch_depth`,
`python_version`, `node_version`, `requirements_file`, `install_command`,
`build_command`, `pages_path`, `require_entry_file`, `artifact_retention_days`,
`timeout_minutes`), plus two of its own:

- `upload`: `true` — upload the built site as the `github-pages` artifact for a
  later deploy job. Set `false` on runs that only check the site builds, so no
  artifact is stored for a deploy that never happens
- `configure_pages`: `false` — run `actions/configure-pages` and export
  `PAGES_BASE_URL`, `PAGES_ORIGIN` and `PAGES_HOST` to `build_command`. Off by
  default because it calls the Pages API, which fails on a repository that has
  not enabled Pages — the common case for a caller that only validates its site.
  Turn it on for the deploying run of a generator that builds absolute links

`pages-deploy.yml` takes `runner`, `timeout_minutes` and `concurrency_key`, and
outputs `page_url`. It builds nothing and checks out nothing of the caller's;
its first steps install the library's publication guard from the library's own
commit. The write scopes are only ever live in a job that runs no third-party
code.

```yaml
name: Docs
on:
  push:
    branches: [main]
    paths: [docs/**, mkdocs.yml, requirements-docs.txt]
  pull_request:
    paths: [docs/**, mkdocs.yml, requirements-docs.txt]

permissions:
  contents: read

jobs:
  build:
    uses: nikolareljin/ci-helpers/.github/workflows/pages-build.yml@production
    permissions:
      contents: read
      pages: read
    with:
      python_version: "3.12"
      requirements_file: "requirements-docs.txt"
      build_command: "mkdocs build --strict"
      pages_path: "site"
      upload: ${{ github.ref == 'refs/heads/main' }}

  deploy:
    needs: build
    if: ${{ github.ref == 'refs/heads/main' && github.event_name != 'pull_request' }}
    uses: nikolareljin/ci-helpers/.github/workflows/pages-deploy.yml@production
    permissions:
      pages: write
      id-token: write
```

On a pull request the `deploy` job is skipped, so its token is never minted and
the run holds no write scope anywhere.

**Concurrency:** `pages-deploy.yml` serialises on
`ci-helpers-pages-deploy-<key>`, which is deliberately *not* the
`ci-helpers-pages-<key>` group `pages.yml` uses. A called workflow's group is
evaluated alongside its caller's, so sharing the name would leave the deploy
queued behind the run that started it. The same rule applies to your own
workflow: do not name a group `ci-helpers-pages-deploy-*`.

## pnpm + Pages

Workflow: `.github/workflows/pnpm-pages.yml`

Builds a pnpm monorepo, optionally runs a Playwright capture script to produce
screenshots and videos, runs a static-site generator, and deploys the result to
GitHub Pages. Requires `pages: write` and `id-token: write` in the caller.

Defaults:

- `runner`: `ubuntu-latest`
- `concurrency_key`: `""` - overrides `github.ref` in the concurrency group, for callers publishing several sites from one ref

The workflow keys its own concurrency group as `ci-helpers-pnpm-pages-<key>`,
so a caller needs no `concurrency:` block for it. Add one only to serialise
the caller's *own* runs, and give it a name that is not `pages-<ref>`. Two callers
publishing different sites from one ref pass distinct `concurrency_key`
values and stop queueing behind each other.

- `working_directory`: `.` — set to a subdirectory when the pnpm workspace root is not the repo root
- `fetch_depth`: `0` — full history; this is the safe default for tag-based tooling (e.g. changeset
  version, release scripts); set to `1` for faster shallow clones when no tag/history access is needed
- `node_version`: `22`
- `pnpm_version`: `latest`
- `build_command`: `pnpm build` — runs before the capture and generate steps
- `capture_command`: `""` — optional; set to e.g. `node scripts/capture.mjs` to run a
  Playwright-based capture script before site generation
- `generate_command`: `node docs/generate.mjs` — generates the static site into `pages_path`
- `pages_path`: `docs/site` — directory uploaded to Pages (relative to `working_directory`)
- `install_playwright`: `false` — set to `true` to install the Playwright browser before capture
- `playwright_browser`: `chromium` — must be one of: `chromium`, `firefox`, `webkit`, `chrome`, `msedge`;
  validated before install so failures are deterministic

Notes:

- `pages: write` and `id-token: write` are scoped to the `deploy` job only; the `build` job
  only requires `contents: read`, so caller-supplied commands cannot exchange OIDC tokens.
- `playwright_browser` is validated against known Playwright browser names before install; an
  `::error::` annotation is emitted and the job fails immediately on an unknown value.
- The `playwright_browser` input is passed via `$PW_BROWSER` (not direct interpolation) to
  avoid shell-injection risk.
- All `run:` steps use `shell: bash` with `set -euo pipefail`, consistent with other pnpm presets.
- `pages_path` is automatically prefixed with `working_directory` when not `.`.

Required caller permissions:

```yaml
permissions:
  contents: read
  pages: write
  id-token: write
```

Example (with Playwright capture):

```yaml
jobs:
  pages:
    uses: nikolareljin/ci-helpers/.github/workflows/pnpm-pages.yml@production
    permissions:
      contents: read
      pages: write
      id-token: write
    with:
      build_command: "pnpm build"
      capture_command: "node scripts/capture.mjs"
      install_playwright: true
      playwright_browser: "chromium"
```

Example (generate only, no capture):

```yaml
jobs:
  pages:
    uses: nikolareljin/ci-helpers/.github/workflows/pnpm-pages.yml@production
    permissions:
      contents: read
      pages: write
      id-token: write
    with:
      build_command: "pnpm build"
      generate_command: "node docs/generate.mjs"
      pages_path: "docs/site"
```

## pnpm + Cypress

Workflow: `.github/workflows/pnpm-cypress.yml`

Defaults:

- `node_version`: `22`
- `pnpm_version`: `latest`
- `lint_command`: `""` — lint is disabled by default; set to e.g. `pnpm run lint` to enable
- `test_command`: `pnpm run test`
- `build_command`: `pnpm run build`
- `e2e_command`: `pnpm exec cypress install && pnpm exec cypress run --component`
- `upload_cypress_artifacts`: `true` — uploads videos and screenshots on failure
- `cypress_videos_path`: `cypress/videos`
- `cypress_screenshots_path`: `cypress/screenshots`

Optional test result upload:

- `upload_test_results`: `false` — set to `true` to upload the JUnit XML as an artifact and write a test summary (totals and failures) to the job summary
- `test_results_path`: `test-results/**/*.xml` — glob for Cypress JUnit output
- `artifact_suffix`: `""` — appended to `cypress-videos`, `cypress-screenshots`, `junit-xml-cypress`, and the `Tests` check name; use in a matrix to avoid collisions

Notes:

- Default runs Cypress in **component test** mode (`--component`), which bundles and
  tests components directly — no running server needed. Override `e2e_command` to
  switch to full E2E mode against a preview server.
- For E2E mode: `pnpm exec cypress install && pnpm dlx start-server-and-test 'pnpm run preview' http://localhost:4173 'pnpm exec cypress run'`

Example (component tests):

```yaml
jobs:
  cypress:
    uses: nikolareljin/ci-helpers/.github/workflows/pnpm-cypress.yml@production
    with:
      node_version: "22"
```

Example (E2E against preview server):

```yaml
jobs:
  cypress:
    uses: nikolareljin/ci-helpers/.github/workflows/pnpm-cypress.yml@production
    with:
      node_version: "22"
      e2e_command: "pnpm exec cypress install && pnpm dlx start-server-and-test 'pnpm --filter demo preview' http://localhost:4173 'pnpm exec cypress run'"
```

## Playwright (yarn)

Workflow: `.github/workflows/playwright.yml`

Defaults:

- `node_version`: `22`
- `e2e_command`: `yarn install --frozen-lockfile && npx playwright install --with-deps && npx start-server-and-test 'yarn dev' http://localhost:3000 'npx playwright test'`

Notes:

- The tools run through `npx`, not `yarn dlx`. `dlx` exists only in Yarn Berry,
  while `--frozen-lockfile` is Yarn 1 syntax, so a command using both
  runs on neither line: Yarn 1.22 answers
  `error Command "dlx" not found.` `npx` ships with Node,
  prefers a binary already in `node_modules/.bin`, and fetches only when there
  is none.

  **Yarn Berry with PnP is the exception.** With no `node_modules`, resolving a
  binary needs Yarn's own resolver, so such a repository should override:

  ```yaml
  e2e_command: "yarn install --immutable && yarn dlx playwright install --with-deps && yarn dlx start-server-and-test 'yarn dev' http://localhost:3000 'yarn playwright test'"
  ```

  Note `--immutable` rather than `--frozen-lockfile`: Berry's own spelling.
- Uses Yarn. For pnpm monorepos use `pnpm-playwright.yml` instead.

Example:

```yaml
jobs:
  playwright:
    uses: nikolareljin/ci-helpers/.github/workflows/playwright.yml@production
    with:
      node_version: "22"
      e2e_command: "npx start-server-and-test 'yarn dev' http://localhost:4173 'npx playwright test'"
```

## Cypress (yarn)

Workflow: `.github/workflows/cypress.yml`

Defaults:

- `node_version`: `22`
- `e2e_command`: `yarn install --frozen-lockfile && npx cypress install && npx start-server-and-test 'yarn dev' http://localhost:3000 'npx cypress run'`

Notes:

- The tools run through `npx`, not `yarn dlx`. `dlx` exists only in Yarn Berry,
  while `--frozen-lockfile` is Yarn 1 syntax, so a command using both
  runs on neither line: Yarn 1.22 answers
  `error Command "dlx" not found.` `npx` ships with Node,
  prefers a binary already in `node_modules/.bin`, and fetches only when there
  is none.

  **Yarn Berry with PnP is the exception.** With no `node_modules`, resolving a
  binary needs Yarn's own resolver, so such a repository should override:

  ```yaml
  e2e_command: "yarn install --immutable && yarn dlx cypress install && yarn dlx start-server-and-test 'yarn dev' http://localhost:3000 'yarn cypress test'"
  ```

  Note `--immutable` rather than `--frozen-lockfile`: Berry's own spelling.
- Uses Yarn. For pnpm monorepos use `pnpm-cypress.yml` instead.

Example:

```yaml
jobs:
  cypress:
    uses: nikolareljin/ci-helpers/.github/workflows/cypress.yml@production
    with:
      node_version: "22"
      e2e_command: "npx start-server-and-test 'yarn dev' http://localhost:4173 'npx cypress run'"
```

## Cloudflare Workers

Workflows: `.github/workflows/cloudflare-deploy.yml`, `.github/workflows/cloudflare-build.yml`

Two workflows, not one, and no orchestrator wrapping them. `cloudflare-build.yml`
declares no secrets at all; `cloudflare-deploy.yml` declares the token and the
Environment. GitHub validates a called workflow's declared permissions and
secrets when the run starts — before any job-level `if:` — so a single combined
workflow would put a live deploy credential in scope on pull-request runs, while
npm postinstall scripts and build plugins execute. Splitting them is the only
way a caller can decline that.

This differs from `pages.yml`, which *does* ship an orchestrator. There, the
deploy half is useless alone, so an orchestrator earns its place. Here the
deploy workflow is already self-sufficient, and an orchestrator would force
`secrets: inherit` onto every event it handles.

### Before anything deploys

1. Create an API token at <https://dash.cloudflare.com/profile/api-tokens> with
   **Account > Workers Scripts > Edit** on the account that owns the Worker.
   Binding a KV namespace does not need **Workers KV Storage > Edit**.
2. Add it as `CLOUDFLARE_API_TOKEN`, on the Environment you are deploying to.
3. Add `CLOUDFLARE_ACCOUNT_ID` as a repository or environment **variable**. It
   is an identifier, not a credential, and a readable one in the log is what
   tells you a deploy landed on the wrong account. A secret of the same name
   also works.
4. Add a `BASE_URL` variable on that Environment — the host the smoke test
   checks. `smoke_path` defaults to `/health`, so **without this the deploy
   succeeds and the run then goes red at the smoke step**. Set `base_url:`
   instead if you would rather pass it as an input, or `smoke_path: ""` to turn
   the check off (and lose the only thing that proves the deploy took effect).
5. Set the repository variable `CLOUDFLARE_DEPLOY_ENABLED` to `true`. Until you
   do, every run is a visible no-op that explains itself in the job summary.
6. On a production Environment, add a required reviewer. The workflow puts the
   Environment on its own deploy job, which is what makes the reviewer apply.

### 1. A release tag deploys production

```yaml
name: deploy
on:
  push:
    tags: ['[0-9]+.[0-9]+.[0-9]+']

jobs:
  deploy:
    uses: nikolareljin/ci-helpers/.github/workflows/cloudflare-deploy.yml@production
    secrets: inherit
    permissions:
      contents: read
    with:
      enabled: ${{ vars.CLOUDFLARE_DEPLOY_ENABLED }}
      node_version: "22"
      build_command: "npm run build"
      config_glob: "dist/*/wrangler.json"
      smoke_version_path: /api/status
```

No `environment:` is needed: a bare-SemVer tag push resolves to
`production_environment`, which defaults to `production`. An rc tag does not:
`1.2.3-rc1` is rejected by the same check, so a release candidate cannot reach
production by accident.

**Keep the tag filter above.** A tag that is not bare SemVer resolves to no
environment, and that is a hard error — the run goes **red**, it is not skipped.
That is the right behaviour for a caller who forgot `environment:`, but with
`tags: ['*']` it means every rc tag reports a failure. Either filter the trigger
as shown, or pass `environment:` explicitly.

### 2. A dispatch picks its environment

```yaml
name: deploy
on:
  workflow_dispatch:
    inputs:
      environment:
        type: choice
        options: [staging, production]

jobs:
  deploy:
    uses: nikolareljin/ci-helpers/.github/workflows/cloudflare-deploy.yml@production
    secrets: inherit
    permissions:
      contents: read
    with:
      enabled: ${{ vars.CLOUDFLARE_DEPLOY_ENABLED }}
      environment: ${{ inputs.environment }}
      node_version: "22"
      build_command: "npm run build"
      config_glob: "dist/*/wrangler.json"
```

### 3. Validate on pull requests, deploy from tags

The shape that keeps the token out of pull-request runs entirely.

```yaml
name: worker
on:
  pull_request:
  push:
    tags: ['[0-9]+.[0-9]+.[0-9]+']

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

  deploy:
    if: ${{ github.event_name == 'push' }}
    uses: nikolareljin/ci-helpers/.github/workflows/cloudflare-deploy.yml@production
    secrets: inherit
    permissions:
      contents: read
    with:
      enabled: ${{ vars.CLOUDFLARE_DEPLOY_ENABLED }}
      node_version: "22"
      build_command: "npm run build"
      config_glob: "dist/*/wrangler.json"
      smoke_version_path: /api/status
```

The pull-request run writes no `secrets:` line, so no Cloudflare credential is
in scope for it.

### 4. What the build can read

`build_command` runs in the `build` job, which holds no Cloudflare secret and
no Environment. These variables are exported for it:

| Variable | Meaning |
|---|---|
| `CLOUDFLARE_ENV` | the resolved environment, set on the build step only; this is **wrangler's own** environment selector, which build plugins read |
| `CF_DEPLOY_ENV` | the same value, under a name wrangler does not read |
| `CF_DEPLOY_COMMAND` | `deploy` / `versions upload` / `pages deploy` |
| `CF_DEPLOY_VERSION` | the version string |
| `CF_DEPLOY_REF` | the checked-out ref |
| `CF_DEPLOY_BASE_URL` | the resolved smoke base, from `base_url` or a repository `BASE_URL` |
| `CF_DEPLOY_ARGS` | `deploy_args`, verbatim |

The deploy itself is the library's: the `deploy` job runs its pinned wrangler
on the bundle the `build` job uploaded. `deploy_command` and
`wrangler_command` are removed, and a run that sets either fails.

### Cloudflare Pages

Pages is an input combination. The build job uploads the directory named first
in `deploy_args`, and the deploy job runs `wrangler pages deploy` on that copy;
`config_path` and `config_glob` do not apply and are refused. It passes
`--no-bundle`, so a `_worker.js` (file or directory) is uploaded as it is: bundle
it in `build_command`, because the deploy job runs no esbuild. Neither lane has
been run against a live account from this repository.

```yaml
    with:
      enabled: ${{ vars.CLOUDFLARE_DEPLOY_ENABLED }}
      environment: staging
      command: "pages deploy"
      wrangler_env: none          # `wrangler pages deploy` rejects --env
      version_var: ""             # and it has no --var either
      build_command: "npm run build"
      deploy_args: "dist --project-name example-site"
```

The token needs **Account → Cloudflare Pages → Edit** instead of the Workers
scope.

### Pushing KV entries or seed data

**There is no input for it.** The deploy job runs no caller command, so a data
push runs in a job of your own, after this workflow, with its own token:

```yaml
  seed:
    needs: deploy
    if: ${{ needs.deploy.outputs.deployed == 'true' }}
    environment: production
    runs-on: ubuntu-latest
    permissions:
      contents: read
    steps:
      - uses: actions/checkout@<sha> # pin it
        with:
          persist-credentials: false
      - run: ./scripts/seed-kv.sh
        env:
          CLOUDFLARE_API_TOKEN: ${{ secrets.CLOUDFLARE_KV_TOKEN }}
```

Writing KV needs *Workers KV Storage > Edit*, which a Worker deploy does not;
a separate token keeps the deploy token narrow. Guard the job with
`== 'true'`, never a bare truthiness test (a job output is a string, and
`"false"` is truthy). Make the push idempotent, or have it refuse when data is
already there: deploys get re-run.

## Overriding defaults

Presets forward the pass-through inputs listed at the top of this page, and
most accept the engine's command inputs too. For example, to add Docker and
E2E in the Node preset:

```yaml
jobs:
  node:
    uses: nikolareljin/ci-helpers/.github/workflows/node.yml@production
    with:
      node_version: "22"
      docker_command: "docker build -t myapp:ci ."
      e2e_command: "npx start-server-and-test 'yarn dev' http://localhost:3000 'npx cypress run'"
```
