# CI Security Best Practices

This document covers general security practices for using CI workflows in this repository.

## Secrets Handling
- Store secrets in GitHub Actions Secrets (repo or org).
- Never commit keys or credentials to source control.
- Use `::add-mask::` for secrets before use.
- Disable shell tracing (`set +x`) in steps that handle secrets.

## Service Credentials
- Use least-privilege service accounts.
- Rotate keys on a schedule (e.g., every 90 days).
- Revoke keys immediately if leaked.

## Apple App Store Connect
- Use App Store Connect API keys (not user passwords).
- Store .p8 in base64 format in secrets.

## Google Play
- Use a dedicated service account with release permissions.
- Keep JSON key in GitHub Secrets only.

## Fastlane Match
- Store signing assets in a **private** repository.
- Restrict access to the certificate repo.

## Logs & Artifacts
- Avoid printing secrets in logs.
- Do not upload logs that contain secrets.
- Limit artifact retention to what you need.

## Trusted Dependencies
- Pin critical tool versions (Fastlane, Flutter) in CI where possible.
- Review changes to workflows and actions.

## Allowed Actions
A third-party action runs inside the job with the checkout, the job token
and every secret the step is given. This repository keeps one explicit list
of the actions its workflows and actions may run, `ALLOWED_ACTIONS` in
`scripts/check_scan_egress.py`, and refuses every other, however it is
pinned:

| Pattern | Reason | Where |
|---|---|---|
| `actions/*` | GitHub's own actions | anywhere |
| `github/*` | GitHub's own actions (CodeQL) | anywhere |
| `azure/artifact-signing-action` | Microsoft, Azure Artifact Signing, SHA-pinned | `tauri-release.yml`, job `sign-windows` only |

This library's own actions and workflows and local `./` paths need no entry.
No other third-party action runs anywhere.

To propose an addition: open a pull request that adds the entry to
`ALLOWED_ACTIONS` with its reason in the comment, and, for an action that
handles credentials, the file and job it is bound to. `workflow-yaml-check`
fails on any `uses:` outside that list; `tests/scan_egress_test.sh` holds
the gate to that.

## Cache Trust
A cache entry is written by whichever run owned its key first: a default
branch build whose dependency scripts were compromised, or the post-job save
of `actions/cache`, which stores whatever the job left under the path after
every step ran, the caller's build scripts included. The entry is a tar
archive, and restore unpacks it where its members point, not only under the
declared path, so a digest check on the restored file comes too late: the
entry can have overwritten the library checkout or the workspace already. A
job that restores any entry and then signs, pushes or uploads what it built
has put unread content into a release. `scripts/check_cache_trust.py`, run
by `workflow-yaml-check`, holds every workflow and action to this:

| Job | Restore | Save |
|---|---|---|
| trusted: reads a `secrets.*` other than `GITHUB_TOKEN`, names a deployment `environment:`, holds any `write` permission, is needed by such a job, is called by one on a publish chain or runs with a caller's write token (a called job with no `permissions:` in a workflow with none), or is in a workflow named for release, deploy, publish, sign or submit | none: no `actions/cache`, no `actions/cache/restore`, no BuildKit `type=gha` (in a step or in the job's or workflow's `env:`), no `uses:` written as an expression (a third-party cache action such as `astral-sh/setup-uv` or `ruby/setup-ruby` is refused in every job by `scripts/check_scan_egress.py`); every `actions/setup-*` step writes its action's off value (`cache: false` for setup-go and setup-dotnet, `cache: ""` for setup-python and setup-java, `cache: ""` and `package-manager-cache: false` for setup-node), as a missing key is the action's default and setup-go's is on | none |
| plain | anything, the downloaded-archive caches of Flutter and Godot included | `actions/cache/save` two steps after its `actions/cache/restore`, right after the dependency fetch, before any step that runs `inputs.<name>command` (`inputs.install-command` and `inputs['x_command']` included), and after none when the job's or workflow's `env:` carries one |

`actions/cache` itself is used nowhere: its save runs when the job ends.
Release, deploy and publish jobs download every toolchain and dependency on
every run and are slower for it: by the dependency fetch (npm, pip, Maven,
NuGet, Go modules, gems, cargo registry), the toolchain archive (Flutter,
Godot), a full `target/` build for Rust, every Docker layer for
`docker-multiarch.yml`, and a cold `Library` import for `unity.yml`, the
largest of these. That is time and runner minutes on each release, not
on each pull request. A plain CI job keeps `setup-*` caches: it
holds no secret and no write token, and nothing it restores reaches a
release. A coverage preset (`node-coverage.yml` and the others) runs its
commands in `ci-coverage.yml`, where every cache is off: the job that
follows holds the Codecov token and sends what that job saved. A composite action is held to the trusted rules, as it runs inside
whatever job calls it.

## Library Isolation

The control is structure: a step that holds a secret or a write token
(registry login, release upload, signing, publishing, a licence) must run in
a job with no caller-controlled step, or before the first one. A caller step
runs as the runner's user and can write `GITHUB_ENV`, `GITHUB_PATH`, the
workspace and `RUNNER_TEMP`, and can leave a process running; nothing inside
the same job is a trust boundary against it. Moving every publish step into
such a job is separate work and not complete yet.

What follows is defence in depth for the library steps that still share a
job with caller code. The control is the second part of this work: publish,
sign and login steps move to jobs with no caller code, and that change
follows this one. A workflow that runs one of the library's scripts
checks the library out at `job.workflow_sha` into `.ci-helpers-scripts` (or
reads `scripts/` from the `.ci-helpers-publication`, `.ci-helpers-actions`
or `.ci-helpers-security` checkout it already has), and the step right after
it runs
`scripts/lib_isolate.sh`:

| What | How |
|---|---|
| commit | the checkout's `.git/HEAD` must be a regular file holding exactly `job.workflow_sha` (a detached checkout); no git binary runs, so no hook, fsmonitor or config can act, and the step works under `env -i` on Windows too |
| copy | `scripts/`, `toolchain-pins.env` and `scanner-pins.env` go to a fresh `mktemp -d` under `RUNNER_TEMP`, and `vendor/script-helpers` with `--vendor`; anything other than a regular file or a directory is refused |
| hash | sha256 over every directory path and every file's content and path, recorded as the step output `hash`, with `lib` (the copy) and `pins` (sha256 of `toolchain-pins.env`, for cache keys) |
| mode | files and directories read-only; the job's last step, `if: always()`, makes them writable again so a self-hosted runner can clear its `_temp` |
| checkout | removed from the workspace; kept only with `--keep`, for a checkout that also holds a composite action the job uses next |

Each step that runs library code, the isolate step and the release step
included, has two layers:

- its `env:` sets `BASH_ENV`, `ENV`, `SHELLOPTS`, `BASHOPTS`, `PS4`,
  `LD_PRELOAD`, `LD_LIBRARY_PATH`, `LD_AUDIT`, the `DYLD_*` loader
  variables, `PYTHONPATH`, `PYTHONSTARTUP`, `PERL5LIB`, `PERL5OPT`,
  `RUBYOPT`, `NODE_OPTIONS`, `GIT_DIR`, `GIT_CONFIG_PARAMETERS` and
  `GIT_EXEC_PATH` to `""`. A step's `env:` wins over `GITHUB_ENV`, so these
  never reach the shell the runner starts;
- `shell: /bin/sh -e {0}` in a job whose `runs-on` names a Linux or macOS
  runner, so bash's startup handling is not on the path where `sh` is
  dash. The path is absolute because the runner looks a bare `sh` or `bash`
  up on `PATH` with the `GITHUB_PATH` entries first, so a caller could
  supply the shell itself. A job whose `runs-on` is an expression (a
  `runner` input, a matrix) can land on Windows, where `/bin/sh` is not a
  path the runner can start, so it keeps `shell: sh`; a Windows job uses
  `bash`. In those jobs a `GITHUB_PATH` entry can still supply the shell.
  This is a known limit: moving publish, sign and login steps to jobs with
  no caller code closes it;
- `set +xv`, then a refusal when an exported `BASH_FUNC_*` is present (where
  `sh` is bash, on macOS and Git Bash);
- `exec /usr/bin/env -i PATH=/usr/bin:/bin HOME="$HOME" LANG=C.UTF-8
  NAME="$NAME"... /bin/bash --noprofile --norc`: an allowlist of named
  variables (the step's own `env:` keys and the runner's `GITHUB_*` and
  `RUNNER_*` files and paths), never one that changes bash, the loader,
  Python, Perl or git. A step that passes a secret on starts the clean bash
  through a bash that gets only the variable names to keep
  (`exec /usr/bin/env -u BASH_ENV ... /bin/bash --noprofile --norc -c
  '<keep>' ci-helpers-env 'HOME NAME...'`; the `-u` names are the bash and
  loader start-up variables, also blanked in the step's `env:`), drops every other exported name with `/usr/bin/env -u`, and
  execs the clean bash. The secret stays in the environment and is never an
  argument, which `/proc/<pid>/cmdline` would show to every process of the
  runner's user. It fails closed: when `env -0` fails, its listing lacks
  the end marker or `PATH`, or it holds an entry `env -u` cannot remove
  (no `=`, or an empty name), nothing runs.

Inside, the step copies the copy to a fresh directory, hashes that with
tools at absolute paths, compares it to `LIB_HASH`, and only then runs a
script from it, as `/bin/bash` or `/usr/bin/python3 -I`. Before the script
runs, `scripts/lib_path.sh` (sourced from the checked copy) gives it the
step's `PATH` back, because toolchains live there, behind a fresh
directory of links to the `/usr/bin` or `/bin` copies of `git`, `gh`,
`curl`, `wget`, `tar`, `gzip`, `xz`, `unzip`, `zip`, `sha256sum`,
`shasum`, `gpg`, `openssl`, `ssh`, `scp`, `docker` and `cosign`, where they
exist. A `GITHUB_PATH` entry can still shadow every other tool (`python3`,
`node`, `php`, `cargo` and the like, which a toolchain step selects there),
and those tools where the system has no copy (`gh` on macOS). A step
that holds a token, password or licence (`github_release.sh`,
`docker_login.sh`, `unity_test.sh`, `wp_org_deploy.sh`, `ssh_deploy.sh`,
`fly_deploy.sh`, `vercel_deploy.sh`, `netlify_deploy.sh`,
`aws_deploy.sh`, `gcp_deploy.sh`, `azure_deploy.sh`,
`alicloud_deploy.sh`, `render_deploy.sh`, `railway_deploy.sh`,
`npm_publish.sh`, `artifactory_publish.sh`, `vscode_publish.sh`,
`browser_extension_publish.sh`, `amazon_appstore.sh`,
`notify_webhook.py`, `codecov_upload.sh`, `docs_refresh.sh`) sources
`lib_path.sh secret` instead:
its `PATH` is the links, `/usr/bin` and `/bin` only, and the step's `PATH`
is dropped.

The step that checks a library checkout's commit runs under
`/bin/bash --noprofile --norc -e -o pipefail {0}` (bare `bash` where
`runs-on` is an expression or Windows) with the same blanks
except the `GIT_*` ones (an empty `GIT_DIR` stops git), and runs git as
`"${genv[@]}" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null "$git" -c
core.fsmonitor= -c core.hooksPath=/dev/null -C <checkout> rev-parse HEAD`,
with `git` the first of `/usr/bin/git`, `/mingw64/bin/git.exe`,
`/clangarm64/bin/git.exe` and `/cmd/git.exe` that exists (`env` does not
add `.exe`). `genv` is
`/usr/bin/env -i PATH=/usr/bin:/bin`; under Git Bash, where `git.exe` does
not start without the Windows environment, it is `/usr/bin/env` with each
`GIT_*` variable that points git elsewhere unset.

The publication guard runs from the read-only copy, as the first thing a
writer job does. The job checks out `scripts/` and `vendor/script-helpers`
at `job.workflow_sha` into `.ci-helpers-security`; the isolate step runs
`lib_isolate.sh .ci-helpers-security --vendor`, so the copy and its hash
cover `vendor/script-helpers` and the checkout leaves the workspace; and a
library step runs `scripts/publication_guard.sh` after the hash check. That
script starts the vendored `install-publication-hooks.sh --ci`, which
stages the hooks and a `gh` wrapper under `RUNNER_TEMP` and writes
`core.hooksPath` to `GITHUB_ENV`. Only library checkouts and isolate steps
come before the guard, so no `GITHUB_PATH` entry exists yet and the
installer runs with the step's `PATH`: it records where `gh` is for its
wrapper, and a link under the step's own copy is gone when the step ends.
The installer starts in the clean environment: a `GIT_CONFIG_COUNT` or a
proxy variable from the runner's own environment does not reach it, and the
hooks are git's config entry 0.

A writer job is a job with steps that holds any `write` permission, its own
or the workflow's when it declares none (a job's `permissions` block
replaces the workflow's whole), or that runs `git push`. `write-all` counts,
and so does a job with no `permissions` block at either level: its token is
the repository default. A level that is neither `read` nor `none` counts as
`write`. `scripts/check_scan_publication.py` fails a writer
job without the guard, so a job that writes through `gh` or the API with
`pull-requests: write` or `issues: write` installs it like one that pushes.
One permission makes no writer (`NOT_PUBLISHING` in the gate):

| Permission | Why it is not a writer |
|---|---|
| `id-token: write` | Mints an OIDC token for another service; it grants no write on GitHub. |

Every other scope counts, one GitHub adds later included: `actions`,
`attestations`, `checks`, `pages`, `security-events` and `statuses` each
put text on a run, a commit, a pull request or a site, and `packages`
pushes an image or a package that can carry any file.

A token that is not the job's own writes whatever `permissions` says, so
these make a writer too, with read-only permissions:

| In the job | Example |
|---|---|
| `GH_TOKEN`, `GITHUB_TOKEN`, `GH_ENTERPRISE_TOKEN` or `GITHUB_ENTERPRISE_TOKEN` in a step's, the job's or the workflow's `env:` with a value other than `${{ github.token }}` or `${{ secrets.GITHUB_TOKEN }}` | `GH_TOKEN: ${{ secrets.GH_PAT \|\| github.token }}`, `GH_TOKEN: ${{ steps.app.outputs.token }}` |
| The same in a step's `with:` as `token`, `github-token`, `gh-token`, `repo-token`, `access-token`, `personal-access-token`, `pat`, `ssh-key` or `deploy-key` (hyphen or underscore) | `token: ${{ secrets.GH_PAT }}`, `ssh-key: ${{ secrets.DEPLOY_KEY }}` |
| `create-github-app-token` | `uses: actions/create-github-app-token@<sha>` |
| A command that publishes | `gh pr\|issue\|release\|gist create\|edit\|comment\|upload\|review\|merge`, options between the two words included; `gh api` with a `-X`/`--method` other than the literal `GET`, with none and `-f`, `-F`, `--field`, `--raw-field` or `--input`, or with arguments from an array or `$@`; `wingetcreate submit` or `--submit` |
| A secret in the job's `env:` or in a `run:` text, and a `run:` that names `--token`, one of the four token variables, `gh auth`, `api.github.com`, `uploads.github.com`, `GITHUB_API_URL` or `GITHUB_GRAPHQL_URL` | `GH_TOKEN="$PAT" gh workflow run release.yml`, `tool publish --token "$T"` |

`secrets.GITHUB_TOKEN` and `github.token` are the job's own token, which
`permissions` bounds. A secret under another name (`NPM_TOKEN`, a registry
password) is not counted by its name.

The gate reads the workflow text. A command counts wherever it stands in a
`run:`, a comment or a quoted string included. A command a script file
runs, or one a shell builds at run time (an alias, `eval`), is not seen:
the permission and token rows above are what catch that job.

The guard covers git commits and pushes, `gh api`, and
`gh pr|issue|release|gist` with `create`, `edit`, `comment`, `review` or
`upload` as the next word. Another `gh` command (`gh pr merge --body`,
`gh workflow run -f`, `gh pr -R owner/repo comment`) runs unchecked, and so
does a write an action or another program makes through the API
(`actions/github-script`, `github/codeql-action/upload-sarif`,
`actions/deploy-pages`, `docker push`, `wingetcreate`); files are checked by
the `publication-check` action. The guard needs `gh`, `git` and `python3` on
the runner and fails the job without them.

A composite or node action from a library checkout (`publication-check`,
`macos-sign`, `windows-sign` and the scan actions)
runs from the workspace through `uses:`, so it cannot run from the copy.
Instead:

- nothing runs between its checkout and the `uses:` step but the checkout's
  own commit check, isolate and library steps, other actions from that
  checkout, and actions pinned to a commit SHA. Where a workflow step must
  run in between (release notes, staging), the job removes the checkout
  and checks it out and verifies it again right before the action;
- the `uses:` step sets the same blanks as the commit check, so
  `NODE_OPTIONS` or `BASH_ENV` from `GITHUB_ENV` does not reach the action;
- inside each action under `.github/actions`, every step sets those blanks
  too, for a caller that uses the action directly. The Linux and macOS
  actions (`macos-sign`, `trivy-scan`, `wp-plugin-check`,
  `pimcore-bundle-check`, `changed-paths`) name their shell as `/bin/bash --noprofile
  --norc -e -o pipefail {0}`; the actions callers also run on Windows (the
  gitleaks, foxguard and data-safety scans, `publication-guard`,
  `check-release-tag`, `semver-compare`, `windows-sign`) keep `bash`, or
  `pwsh -NoProfile -NonInteractive`, found on `PATH`. Scripts in the
  action's directory run as `/bin/bash`, and
  `macos-sign` sets `PATH=/usr/bin:/bin:/usr/sbin:/sbin` before it touches
  the certificate.

`scripts/check_lib_isolation.py`, run by `workflow-yaml-check`, fails a
workflow or action that:

- runs a file under a library checkout, or under `$RUNNER_TEMP/ci-helpers-*`,
  other than through the isolate step, or reads one through `env:` or
  `with:` (a pins path, a `hashFiles()` cache key);
- runs the isolate step anywhere but right after its checkout (or right after
  that checkout's `Verify` step), or without the checkout's `if:`;
- reads `$LIB` outside the envelope above, passes a forbidden or renamed
  variable into it, uses the copy before comparing its hash, or runs a
  library script through `PATH`;
- has no `always()` step that releases the read-only copy, or releases it
  under a bare `sh`;
- runs a library step under a bare `sh`, sets `PATH` itself, or runs a
  library script before sourcing `lib_path.sh`;
- runs git on a library checkout other than in the hardened form above, or
  under a bare `bash`, or without the blanks;
- runs a step between a library checkout and an action from it, or uses
  such an action without the blanks; or has a composite step without
  them, under a shell named without its path, or calling `bash` by name;
- uses the `publication-guard` action from a library checkout, runs
  `publication_guard.sh` other than as `/bin/bash
  "$run_lib/scripts/publication_guard.sh"` in a library step whose isolate
  step ran with `--vendor`, or runs any step before it but library
  checkouts and isolate steps;
- changes the guard step: its `run:` is fixed text (`GUARD_STEP` in the
  gate), it sets only `name`, `id`, `shell`, `env` and `run` (an `if:` skips
  it, `continue-on-error` lets the job go on without it), its `env:` holds
  only `LIB`, `LIB_HASH` and the blanks, and no job or workflow `env:` sets
  a name the guard reads from the runner (`GITLEAKS_BIN`, `RUNNER_TEMP`,
  `GITHUB_ENV` and the like);
- compares the copy's hash on a line that does not stop the step (a
  comment, `|| true`), or reads `"$run_lib"/...` before that line;
- runs a step that holds a secret without `lib_path.sh secret`;
- passes a secret to `env`, or to the command `env` starts, as an
  argument (`"$SECRET"`, where `SECRET` is a step, job or workflow `env:`
  key holding a `secrets.*` or `github.token` expression or named like a
  token, password, secret, licence or serial, or a `secrets.*` expression
  itself), in any step;
- passes a `secrets.*` or `github.token` value to any other command as an
  argument, such as `python3 x.py "$WEBHOOK_URL"`, in the run line or a
  library heredoc. A builtin (`printf`, `echo`, `[[ ]]`), an assignment,
  an env prefix (`T="$S" cmd`), stdin and a data heredoc are fine, and so
  is a value that is only `${{ secrets.x != '' }}`. A copy of a secret
  (`U="Bearer $S"`, `read -r U <<< "$S"`, `printf -v U`) counts as the
  secret, also behind an assignment prefix (`IFS=: read -r a b <<< "$S"`),
  and so does a secret fed to `xargs`; a here-string
  (`cmd <<< "$S"`) is stdin. What `read`, `mapfile` or `readarray` takes
  from a stdin that holds a secret is a copy too: its own here-string or
  process substitution (`mapfile -t a < <(printf %s "$S")`), the pipe it
  is on (`printf %s "$S" | while read -r l`), or the pipe or redirection
  of the loop, `if`, `case`, `{ }` group or `( )` subshell around it
  (`done <<< "$S"`), on the same line or a later one. A `read` with its
  own redirection, or on a pipe that holds no secret, is not counted, and
  the output of a command is not counted for a secret in its env prefix
  (`T="$S" cmd | while read -r l`). For `ssh`, `scp`, `sftp` and `rsync` a copy
  is fine only as a `user@host[:path]` destination, so `ssh "$REMOTE" true` with
  `REMOTE="$USER@$HOST"` passes; the secret itself anywhere, or a copy in
  an option (`-e "ssh -i $K"`, `--rsh "$CMD"`) or the ssh remote command,
  does not; the word after a long option is its value unless it holds a
  literal `@` or `:`. The output of a command substitution that refers to a secret
  (`"$(echo "$S")"`) counts as a copy, and so does `declare -n R=S`. A
  secret piped or fed in a heredoc to a shell, a heredoc fed to `xargs`,
  and a secret on stdin of a pipeline that still has a command substitution
  (`printf %s "$S" | cmd "$(cat)"`) are refused, the last even when the
  substitution reads something else. That stdin reaches the body of a loop,
  `if`, `case`, `{ }` or `( )` and the line after a pipe that ends a line
  (`while true; do cmd "$(cat)"; done <<< "$S"`), and so does a process
  substitution (`cmd "$(cat)" < <(printf %s "$S")`, also over several
  lines, past a quote or `$( )` that spans lines; a `<(` never closed is
  refused, and so is a quote, `$( )` or backtick left open at the end,
  except on a heredoc's opening line (`"$(cat <<EOF`) and, after a heredoc,
  on a line with no `<(`) or a call to a function whose body holds a
  substitution or calls such a function (`f <<< "$S"`, also `X=1 f`); a
  here-string feeds only its own command (`tool <<< "$S"; cmd "$(date)"`
  passes), and `$(( ))` is arithmetic unless it is a subshell in `$( )`, as
  in `$((cat) )`. A `#` starts a comment where bash reads one: not after
  the `)` of `$( )` or `<( )` (`$(date)#<(` opens a `<(`). A quoted or
  commented `<<EOF` opens no heredoc. An input named like a password is not
  counted: inputs are in the run log already. The check follows variables
  through one run, not data: a secret written to a file and read back
  (`cmd "$(cat f)"`), one read through an indirect name (`${!N}`, `eval`),
  or one carried between steps in `$GITHUB_ENV` or `$GITHUB_OUTPUT` is not seen,
  and neither is a `read` in a function that is called with the secret on
  stdin, or after `exec <` puts it there. The rule is a heuristic, not a
  shell parser: it catches the common slips, and a determined author can
  get past it;
- runs git on a library checkout later than the step right after it, or on
  the copy;
- mounts the copy or a checkout into a container (`-v`, `--volume`,
  `--mount`, `container.volumes`).

Not covered here: a caller that uses one of these actions directly runs
it after its own steps, which can rewrite the action's files in
`_actions`; a process a caller step leaves running can still rewrite a
checkout between two steps; where `runs-on` is an expression or Windows,
and in the actions that run on Windows, the shell is found on `PATH` (Git
Bash and pwsh live under `C:\Program Files`, and the runner splits
`shell:` at the first space); on Windows `lib_path.sh` leaves the step's
`PATH` as it is; the post step of `publication-check`
runs from its checkout after every other step. Holding publish steps to a
job without caller code is the next section's gate.

## Privileged Jobs

A job that runs code the caller controls (a `*_command` input, the
caller's build, test or install tooling, `debian/rules`, a Dockerfile, a
local action) holds no write permission, no secret other than
`GITHUB_TOKEN` and no `environment:`. Publishing, signing and deploying
run in a separate job that:

- needs the build job and checks out nothing of the caller's;
- downloads the build job's outputs with `actions/download-artifact`;
- writes the build job's sha256 manifest (a job output) to a file, refuses
  the artifact when its file list differs from the manifest or it holds
  anything but regular files, and runs `sha256sum --check --strict` before
  it uses a file;
- joins a file the build job stored as `<name>.split-NNN` parts (over
  60 MiB, so the publication check reads each part in full) only after that
  check; `scripts/artifact_parts.sh` does both ends;
- runs only steps from this workflow, at the workflow's commit.

Every value the build job hands over (file names, the `.changes` name, the
version) is caller-chosen data. The privileged job checks each against a
strict pattern before use: `go-deploy` requires `bin_file` to be a plain
name under `bin/`, `ppa-deb` requires every file a `.changes` or `.dsc`
names to be a plain name in the artifact, and `manifest-version` matches
the whole version value, so a second line cannot pass. The artifact name
itself is matched against the one the build job makes before it is
downloaded (`tauri-release`, `flutter-release`). A directory tree that must
keep its symlinks (a macOS `.app`, an `.xcarchive`) crosses as one
tarball, and `scripts/safe_untar.py` unpacks it itself: one top-level
directory of the expected name, only files, directories and relative
symlinks with no `..` in the target, no `..`, no absolute path, no hard
link or device, no member under a symlink, and every unpacked entry must
resolve under the destination. `artifact_parts.sh verify` refuses when
grep fails (a malformed pattern exits 2), so an error never passes.

The build job stages only regular files: it refuses a symlink and a file that
resolves outside its tree, copies with `cp -P` and checks the staged tree
holds nothing else, so caller code cannot point the artifact at a runner file.
The build job uploads with `retention-days: 1`, under a name that carries
the run id, the attempt and a random suffix, so two calls in one run do not
collide.

`scripts/check_privileged_jobs.py` refuses a job that holds `contents`,
`packages`, `id-token`, `pages`, `deployments`, `attestations` or `actions`
write (or no `permissions:` block, which takes the caller's), a
`secrets.<name>` or an `environment:`, and also runs caller code. It finds
caller code by pattern: a `${{ inputs.<name> }}` ending in `command`,
`cmd`, `script`, `script_path`, `args` or `hook` (plural forms too), any
input used as a command word, a library action handed such an input, a
build, package or install tool as a command word, a script from the
checked-out tree run by a relative path, a dot-directory path or a
workspace path (`$GITHUB_WORKSPACE`, `${{ github.workspace }}`, `$PWD`),
directly or by an interpreter (in a reusable workflow, where that tree is
the caller's; `.ci-helpers-*` library copies excepted), a library script that builds
the caller's tree, or an action that does. Installing a named tool (`dotnet tool install`, `npm install -g`,
`cargo install <crate>`, `go install <path>@<version>`) is not caller code.
A tool the pattern does not know is not seen.

Split: `go-deploy.yml` and `ssh-deploy.yml` (`build`, then `deploy` with
the SSH key),
`fly-deploy.yml` (`build`, then `deploy` with the Fly.io token and the
pinned flyctl),
`vercel-deploy.yml` (`build`, then `deploy` with the Vercel token and the
pinned CLI),
`netlify-deploy.yml` (`build`, then `deploy` with the Netlify token and no
CLI),
`aws-deploy.yml` (`build`, then `deploy` with `id-token: write`, no stored
key and no CLI),
`gcp-deploy.yml` (one `deploy` job with `id-token: write` that checks out
and runs nothing of the caller's, no stored key and no CLI),
`azure-deploy.yml` (`build`, then `deploy` with `id-token: write`, no
client secret and no CLI),
`alicloud-deploy.yml` (`build`, then `deploy` with `id-token: write`, no
AccessKey secret and no CLI),
`railway-deploy.yml` (one `deploy` job that checks out and runs nothing of
the caller's; one step holds the token, no CLI),
`render-deploy.yml` (one `deploy` job that checks out and runs nothing of
the caller's, with the Render API key in one step and no CLI),
`notify.yml` (`gate` with no permissions, then `notify`, which checks out
and runs nothing of the caller's, with the webhook URL in one step),
`coverage-upload.yml` (`gate` with no permissions, then `upload`, which
checks out and runs nothing of the caller's, with the Codecov token in one
step and the pinned CLI),
`node-coverage.yml`, `react-coverage.yml`, `python-coverage.yml`,
`go-coverage.yml`, `rust-coverage.yml`, `java-coverage.yml` and
`csharp-coverage.yml` (`ci`, which runs the caller's commands in
`ci-coverage.yml` with no secret and no cache and saves the named coverage
reports, then `coverage`, which calls `coverage-upload.yml` with the
Codecov token),
`docs-refresh.yml` (`gate`, then `generate` with `contents: read` and the
provider key in the one step that starts docforge, then `publish`, which
runs no docforge code and hands the write token to the target checkout,
the push step and the pull request step),
`npm-publish.yml` (`pack`, then `publish` with `id-token: write` and the
optional npm token in one step, which publishes the packed tarball with
`--ignore-scripts` after a sha256 check),
`artifactory-publish.yml` (`pack`, then `publish` with the Artifactory
token or password in one step, which uploads the collected files after a
manifest check and, with `build_info`, records the build-info from that
same step, with no CLI),
`vscode-publish.yml` (`gate`, which sees each token only as `!= ''`, then
`pack`, then `marketplace` and `openvsx`, each with its one token in one
step, which uploads the packed .vsix over the registry's REST API after a
sha256 check, with no CLI),
`browser-extension-publish.yml` (`gate`, which sees each secret only as
`!= ''`, then `pack`, then `chrome`, `firefox` and `edge`, each with its
store's secrets in one step, which uploads the zipped extension over the
store's REST API after a sha256 check, with no CLI),
`distribute-amazon-appstore.yml` (`gate`, which sees each secret only as
`!= ''`, then `pack`, then `publish` with both Amazon secrets in one step,
which replaces the APK over the App Submission API after a sha256 check,
with no CLI),
`ppa-deb.yml` (`build`, then `ppa` with the GPG and Launchpad keys) and
`manifest-version.yml` (`version`, then `tag-and-dispatch` with the write
token), `docker-multiarch.yml` (`build` to an OCI layout, then `push`
with the registry token, which checks each blob against its digest;
`docker-hub-publish.yml` and `artifactory-docker-publish.yml` call it and
scan the layout in `build`, before the job with the token starts),
`tauri-release.yml` (`build-macos` and `build-windows` unsigned, then
`sign-macos` and `sign-windows` with the Apple, Windows and updater keys,
which run the `tauri-cli` that `build-signer-macos` and
`build-signer-windows` built with no secret, after a sha256 check)
and `flutter-release.yml` (`build`, then `sign-android` with the upload and
Play keys and `upload-app-store` with the `match` and App Store Connect
keys, which run the library's fastlane from an empty directory, never the
caller's lanes).
`java-scan.yml` fetches the NVD data in an `nvd` job that holds
`nvd_api_key` and checks out nothing of the caller's, and the scan job
reads that data from an artifact checked against a sha256 manifest.
`auto-tag.yml` (`production`) and `update-production.yml` (`move`) run this
library's `create_production.sh` from the verified copy, never the
caller's. Each privileged job runs on its own runner input
(`deploy_runner`, `publish_runner`, `tag_runner`, `nvd_runner`,
`push_runner`, `android_sign_runner`, default `ubuntu-latest`;
`macos_sign_runner` and `app_store_runner`, default `macos-latest`;
`windows_sign_runner`, default `windows-latest`):
a reused self-hosted machine can carry state left by the build. The
release workflows (`release-build.yml`, `deb-build.yml`, `rpm-build.yml`,
`go-release.yml`, `rust-release*.yml`, `fpc-release.yml`) already build in
a read-only job. The gate's `PENDING` list names the jobs not yet split,
each with its reason; an entry that passes is itself a finding.

`unity.yml` activates the Unity licence for the caller's test run, so the
licence and the caller's tests share a job; the licence is returned in an
`always()` step after the tests.

`docs-refresh.yml` runs docforge as the same user as the provider key, so any file docforge reads (such as `/proc/self/environ`) could hold it: `scripts/docforge/check_source.py` checks the config and the source directory before docforge starts for that reason.