#!/usr/bin/env bash
# Workflow text in single quotes is meant literally.
# shellcheck disable=SC2016
# SCRIPT: check_lib_isolation_test.sh
# DESCRIPTION: scripts/check_lib_isolation.py refuses a workflow that runs a
#              library script from the workspace checkout, runs git on it
#              later, mounts it into a container or skips the hash check, and
#              accepts the repository's workflows. scripts/lib_isolate.sh
#              copies, hashes and removes a checkout and refuses a wrong one.
# USAGE: bash tests/check_lib_isolation_test.sh
# ----------------------------------------------------
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
gate="$root/scripts/check_lib_isolation.py"
work="$(mktemp -d)"; trap 'chmod -R u+w "$work"; rm -rf "$work"' EXIT
fail=0
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

expect() {  # expect <name> <rc> <yaml>
  local name="$1" want="$2" rc=0
  rm -rf "$work/r"; mkdir -p "$work/r/.github/workflows"
  printf '%s\n' "$3" > "$work/r/.github/workflows/w.yml"
  python3 "$gate" --root "$work/r" > "$work/out" 2>&1 || rc=$?
  [[ "$rc" == "$want" ]] || { echo "FAIL $name: exit $rc, expected $want"; cat "$work/out"; fail=1; }
}

SH='shell: /bin/sh -e {0}'
checkout='      - uses: actions/checkout@0000000000000000000000000000000000000000
        with:
          repository: ${{ job.workflow_repository }}
          ref: ${{ job.workflow_sha }}
          path: .ci-helpers-scripts
          persist-credentials: false'
isolate="$(cat <<'YML'
      - name: Isolate ci-helpers scripts
        id: ci_lib
        shell: /bin/sh -e {0}
        env:
          WF_SHA: ${{ job.workflow_sha }}
          BASH_ENV: ""
          ENV: ""
          SHELLOPTS: ""
          BASHOPTS: ""
          PS4: ""
          LD_PRELOAD: ""
          LD_LIBRARY_PATH: ""
          LD_AUDIT: ""
          DYLD_INSERT_LIBRARIES: ""
          DYLD_LIBRARY_PATH: ""
          DYLD_FRAMEWORK_PATH: ""
          PYTHONPATH: ""
          PYTHONSTARTUP: ""
          PERL5LIB: ""
          PERL5OPT: ""
          RUBYOPT: ""
          NODE_OPTIONS: ""
          GIT_DIR: ""
          GIT_CONFIG_PARAMETERS: ""
          GIT_EXEC_PATH: ""
        run: |
          set +xv
          case "$(/usr/bin/env)" in *BASH_FUNC_*) echo "::error::an exported shell function is in the environment; nothing runs."; exit 1 ;; esac
          exec /usr/bin/env -i PATH=/usr/bin:/bin HOME="$HOME" LANG=C.UTF-8 WF_SHA="$WF_SHA" RUNNER_TEMP="$RUNNER_TEMP" GITHUB_OUTPUT="$GITHUB_OUTPUT" /bin/bash --noprofile --norc .ci-helpers-scripts/scripts/lib_isolate.sh
YML
)"
use="$(cat <<'YML'
      - name: Setup
        shell: /bin/sh -e {0}
        env:
          LIB: ${{ steps.ci_lib.outputs.lib }}
          LIB_HASH: ${{ steps.ci_lib.outputs.hash }}
          RUST_TOOLCHAIN: stable
          BASH_ENV: ""
          ENV: ""
          SHELLOPTS: ""
          BASHOPTS: ""
          PS4: ""
          LD_PRELOAD: ""
          LD_LIBRARY_PATH: ""
          LD_AUDIT: ""
          DYLD_INSERT_LIBRARIES: ""
          DYLD_LIBRARY_PATH: ""
          DYLD_FRAMEWORK_PATH: ""
          PYTHONPATH: ""
          PYTHONSTARTUP: ""
          PERL5LIB: ""
          PERL5OPT: ""
          RUBYOPT: ""
          NODE_OPTIONS: ""
          GIT_DIR: ""
          GIT_CONFIG_PARAMETERS: ""
          GIT_EXEC_PATH: ""
        run: |
          set +xv
          case "$(/usr/bin/env)" in *BASH_FUNC_*) echo "::error::an exported shell function is in the environment; nothing runs."; exit 1 ;; esac
          exec /usr/bin/env -i PATH=/usr/bin:/bin HOME="$HOME" LANG=C.UTF-8 STEP_PATH="$PATH" LIB="$LIB" LIB_HASH="$LIB_HASH" RUST_TOOLCHAIN="$RUST_TOOLCHAIN" \
            /bin/bash --noprofile --norc -euo pipefail -c "$(/bin/cat <<'CI_HELPERS_RUN'
          run_lib="$(/usr/bin/mktemp -d)"
          /bin/cp -RP "$LIB/." "$run_lib/"
          now=x
          [[ "$now" == "$LIB_HASH" ]] || exit 1
          . "$run_lib/scripts/lib_path.sh"
          /bin/bash "$run_lib/scripts/setup_rust.sh"
          CI_HELPERS_RUN
          )"
YML
)"
release='      - name: Release ci-helpers library copy
        if: ${{ always() }}
        shell: /bin/sh -e {0}
        env:
          LIB_0: ${{ steps.ci_lib.outputs.lib }}
          BASH_ENV: ""
          ENV: ""
          SHELLOPTS: ""
          BASHOPTS: ""
          PS4: ""
          LD_PRELOAD: ""
          LD_LIBRARY_PATH: ""
          LD_AUDIT: ""
          DYLD_INSERT_LIBRARIES: ""
          DYLD_LIBRARY_PATH: ""
          DYLD_FRAMEWORK_PATH: ""
          PYTHONPATH: ""
          PYTHONSTARTUP: ""
          PERL5LIB: ""
          PERL5OPT: ""
          RUBYOPT: ""
          NODE_OPTIONS: ""
          GIT_DIR: ""
          GIT_CONFIG_PARAMETERS: ""
          GIT_EXEC_PATH: ""
        run: /bin/chmod -R u+w "$LIB_0"'
build='      - run: make build'
wf() { printf 'jobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n'; printf '%s\n' "$@" "$release"; }
wf_raw() { printf 'jobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n'; printf '%s\n' "$@"; }

expect "isolated, then used after the caller's build" 0 "$(wf "$checkout" "$isolate" "$build" "$use")"
# A job whose default working-directory is a caller's subdirectory: the
# isolate step's relative path then exits 127 unless the step runs from the
# workspace root.
wf_wd() { printf 'jobs:\n  j:\n    runs-on: ubuntu-latest\n    defaults:\n      run:\n        working-directory: %s\n    steps:\n' "$1"; shift; printf '%s\n' "$@" "$release"; }
isolate_ws="${isolate/        id: ci_lib/        id: ci_lib
        working-directory: \$\{\{ github.workspace \}\}}"
[[ "$isolate_ws" != "$isolate" ]] || { echo "FAIL premise: isolate_ws did not change"; fail=1; }
expect "isolate in a subdirectory job" 1 "$(wf_wd 'app' "$checkout" "$isolate" "$use")"
expect "isolate in an input subdirectory job" 1 "$(wf_wd '${{ inputs.working_directory }}' "$checkout" "$isolate" "$use")"
expect "isolate at the workspace root of a subdirectory job" 0 "$(wf_wd 'app' "$checkout" "$isolate_ws" "$use")"
expect "isolate in a workspace-default job" 0 "$(wf_wd '${{ github.workspace }}' "$checkout" "$isolate" "$use")"
expect "workflow-level subdirectory default" 1 "$(printf 'defaults:\n  run:\n    working-directory: app\n'; wf "$checkout" "$isolate" "$use")"

# Issue 375: a secret never becomes an argument of env. The keep form
# passes names; the env -i form may still carry the step's other variables.
keep_line="$(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import check_lib_isolation as c; print(c.KEEP_PREFIX, end="")' "$root/scripts")"
tok_use="${use/RUST_TOOLCHAIN: stable/RUST_TOOLCHAIN: stable
          GH_TOKEN: \$\{\{ secrets.GH_TOKEN \}\}}"
tok_use="${tok_use/          . \"\$run_lib\/scripts\/lib_path.sh\"/          . \"\$run_lib\/scripts\/lib_path.sh\" secret}"
leak_use="${tok_use/RUST_TOOLCHAIN=\"\$RUST_TOOLCHAIN\" \\/RUST_TOOLCHAIN=\"\$RUST_TOOLCHAIN\" GH_TOKEN=\"\$GH_TOKEN\" \\}"
# shellcheck disable=SC1003 # the trailing backslash is literal workflow text
keep_old='exec /usr/bin/env -i PATH=/usr/bin:/bin HOME="$HOME" LANG=C.UTF-8 STEP_PATH="$PATH" LIB="$LIB" LIB_HASH="$LIB_HASH" RUST_TOOLCHAIN="$RUST_TOOLCHAIN" \'
keep_use="${tok_use/"$keep_old"/"${keep_line}HOME STEP_PATH LIB LIB_HASH RUST_TOOLCHAIN GH_TOKEN' \\"}"
[[ "$leak_use" != "$tok_use" && "$keep_use" != "$tok_use" && "$tok_use" != "$use" ]] || { echo "FAIL premise: the issue 375 fixtures did not change"; fail=1; }
expect "secret step that does not pass the secret on" 0 "$(wf "$checkout" "$isolate" "$tok_use")"
expect "secret passed as an env -i argument" 1 "$(wf "$checkout" "$isolate" "$leak_use")"
expect "secret kept by name" 0 "$(wf "$checkout" "$isolate" "$keep_use")"
expect "keep form without HOME" 1 "$(wf "$checkout" "$isolate" "${keep_use/HOME STEP_PATH/STEP_PATH}")"
expect "keep form keeping BASH_ENV" 1 "$(wf "$checkout" "$isolate" "${keep_use/HOME STEP_PATH/HOME BASH_ENV STEP_PATH}")"
expect "keep form keeping a non-name" 1 "$(wf "$checkout" "$isolate" "${keep_use/HOME STEP_PATH/HOME A-B STEP_PATH}")"
expect "keep form with an edited snippet" 1 "$(wf "$checkout" "$isolate" "${keep_use/-u \"\$n\"/-u x}")"
expect "keep form without the start-up -u layer" 1 "$(wf "$checkout" "$isolate" "${keep_use/-u BASH_ENV /}")"
expect "plain step: secret passed to env" 1 "$(wf_raw '      - env:
          NPM_TOKEN: ${{ secrets.NPM_TOKEN }}
        run: /usr/bin/env -i PATH=/usr/bin:/bin T="$NPM_TOKEN" npm publish')"
expect "plain step: secrets expression passed to env" 1 "$(wf_raw '      - run: env X=${{ secrets.NPM_TOKEN }} npm publish')"
expect "plain step: secret-named variable passed to env" 1 "$(wf_raw '      - env:
          DEPLOY_PASSWORD: ${{ inputs.pw }}
        run: env P="${DEPLOY_PASSWORD}" ./deploy')"
expect "plain step: non-secret variable passed to env beside a secret" 0 "$(wf_raw '      - env:
          NPM_TOKEN: ${{ secrets.NPM_TOKEN }}
          REGISTRY: https://registry.example.com
        run: env R="$REGISTRY" npm publish')"
expect "plain step: secret inside a longer env argument" 1 "$(wf_raw '      - env:
          NPM_TOKEN: ${{ secrets.NPM_TOKEN }}
        run: env AUTH="Bearer:${NPM_TOKEN}" ./upload')"
expect "plain step: secret from the job env passed to env" 1 "$(printf 'jobs:\n  j:\n    runs-on: ubuntu-latest\n    env:\n      API_KEY: ${{ secrets.K }}\n    steps:\n      - run: env -i K="$API_KEY" ./x\n')"
expect "plain step: secret from the workflow env passed to env" 1 "$(printf 'env:\n  API_KEY: ${{ secrets.K }}\njobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n      - run: env -i K="$API_KEY" ./x\n')"
expect "plain step: secret as an argument of the command env starts" 1 "$(wf_raw '      - env:
          NPM_TOKEN: ${{ secrets.NPM_TOKEN }}
        run: env -i PATH=/usr/bin:/bin ./upload "a $NPM_TOKEN"')"
expect "plain step: secret read from the environment" 0 "$(wf_raw '      - env:
          NPM_TOKEN: ${{ secrets.NPM_TOKEN }}
        run: npm publish')"
# A secret as an argument of any command, not only env: the process list
# shows it, and tools echo their command line into logs.
expect "plain step: secret as a script argument" 1 "$(wf_raw '      - env:
          WEBHOOK_URL: ${{ secrets.webhook_url }}
        run: python3 x.py "$WEBHOOK_URL"')"
expect "plain step: secret as a braced argument after a test" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          if [[ -n "$T" && -d . ]]; then curl -H "Authorization: ${T}" https://example.com; fi')"
expect "plain step: secret as an argument inside a command substitution" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: out="$(curl -u "x:$T" https://example.com)"')"
expect "plain step: secret from the job env as an argument" 1 "$(printf 'jobs:\n  j:\n    runs-on: ubuntu-latest\n    env:\n      API_KEY: ${{ secrets.K }}\n    steps:\n      - run: ./deploy --key "$API_KEY"\n')"
expect "plain step: secrets expression as an argument" 1 "$(wf_raw '      - run: ./deploy ${{ secrets.K }}')"
expect "plain step: secret copied into another variable, then an argument" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          auth="Bearer $T"
          curl -H "$auth" https://example.com')"
expect "plain step: secret copied by export, then an argument" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: export U="${T}"; ./deploy $U')"
expect "plain step: secret copied by read, then an argument" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: read -r U <<< "$T"; ./deploy "$U"')"
expect "plain step: secret handed to xargs" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: printf %s "$T" | xargs ./deploy')"
# Copies a read or mapfile takes from stdin
# (https://github.com/nikolareljin/ci-helpers/issues/486).
# expect_argv <name> <yaml>: refused, and by the argument rule.
expect_argv() {
  expect "$1" 1 "$2"
  grep -q 'to a command as an argument' "$work/out" || { echo "FAIL $1: refused, but not for an argument"; cat "$work/out"; fail=1; }
}
expect_argv "plain step: secret read in a loop from a here-string on done" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: while read -r l; do ./deploy "$l"; done <<< "$T"')"
expect_argv "plain step: secret read in a loop that ends on a later line" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          while IFS= read -r l; do
            ./deploy "$l"
          done <<< "$T"')"
expect_argv "plain step: secret read in a loop from a heredoc on done" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          while read -r l; do
            ./deploy "$l"
          done <<EOF
          $T
          EOF')"
expect_argv "plain step: secret read from a pipe into a loop" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: printf %s "$T" | while read -r l; do ./deploy "$l"; done')"
expect_argv "plain step: secret read from a pipe into a loop over lines, past a filter" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          printf %s "$T" | base64 -d | while read -r l
          do
            ./deploy "$l"
          done')"
expect_argv "plain step: secret read from a pipe into a group" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          printf %s "$T" | {
            read -r a
            ./deploy "$a"
          }')"
expect_argv "plain step: secret read in a subshell from a here-string" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: ( read -r a; ./deploy "$a" ) <<< "$T"')"
expect_argv "plain step: secret read from a pipe into a subshell over lines" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          printf %s "$T" | (
            read -r a
            ./deploy "$a"
          )')"
expect_argv "plain step: secret read in an if from a here-string on fi" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: if read -r a; then ./deploy "$a"; fi <<< "$T"')"
expect_argv "plain step: secret read in a case from a here-string on esac" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: case x in x) read -r a; ./deploy "$a";; esac <<< "$T"')"
expect_argv "plain step: secret read in a loop from a substitution of it" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: while read -r l; do ./deploy "$l"; done <<< "$(printf %s "$T" | base64 -d)"')"
expect_argv "plain step: secret in a heredoc piped into a loop" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          cat <<EOF | while read -r l; do ./deploy "$l"; done
          $T
          EOF')"
expect_argv "plain step: secret on done wins over the loop's pipe" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: git ls-files | while read -r f; do ./deploy "$f"; done <<< "$T"')"
expect_argv "plain step: secret read in a loop, no space before the here-string" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: while read -r l; do ./deploy "$l"; done<<<"$T"')"
expect_argv "plain step: secret read from a pipe that ends the line before" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          printf %s "$T" |
            while read -r l; do ./deploy "$l"; done')"
expect_argv "plain step: secret read in a loop under a comment that ends in a pipe" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          while true; do
            true # not a pipe |
            read -r l; ./deploy "$l"
          done <<< "$T"')"
# A < inside an expansion is no redirection: the word stays one argument.
expect_argv "plain step: secret after <<< inside a default expansion" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: ./deploy ${U:-x<<<$T}')"
expect_argv "plain step: secret after <<< inside an alternate expansion" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: U=1; ./deploy ${U:+y<<<$T}')"
expect_argv "plain step: secret after < inside a quoted default expansion" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: ./deploy "${U:-x<<<$T}"')"
python3 - "$root/scripts" <<'PY' || { echo "FAIL spaced() splits a word it must not, or not one it must"; fail=1; }
import sys
sys.path.insert(0, sys.argv[1])
import check_lib_isolation as c
whole = ['${X}<f', '${U:-x<<<$T}', '$X<f', '`x`<f', '$(x)<f', '"a"<f', 'a\\b<f', "'a'<f", '<f', '<<<"$T"']
cut = {'done<<<"$T"': ['done', '<<<"$T"'], '}<f': ['}', '<f'], 'a.b/c-d<f': ['a.b/c-d', '<f']}
bad = [w for w in whole if c.spaced([w]) != [w]] + [w for w, want in cut.items() if c.spaced([w]) != want]
print("\n".join(bad))
sys.exit(bool(bad))
PY
expect_argv "plain step: secret read in an inner loop from the outer loop's stdin" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          while read -r h; do
            while read -r f; do ./deploy "$f"; done
          done <<< "$T"')"
expect_argv "plain step: secret read in a case arm from the loop's stdin" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: while true; do case x in a|b) read -r l; ./deploy "$l";; esac; done <<< "$T"')"
expect_argv "plain step: secret copied by mapfile through a process substitution" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: mapfile -t a < <(printf %s "$T"); ./deploy "${a[0]}"')"
expect_argv "plain step: secret read in a loop from a process substitution" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: while read -r l; do ./deploy "$l"; done < <(printf %s "$T")')"
expect_argv "plain step: secret copied by read behind an assignment prefix" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          IFS=: read -r a b <<< "$T"; ./deploy "$b"')"
expect_argv "plain step: secret copied by printf -v behind an assignment prefix" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: LC_ALL=C printf -v U %s "$T"; ./deploy "$U"')"
expect_argv "plain step: secret on stdin of a group, substitution past a case pattern" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: printf %s "$T" | { case x in a) :;; esac; ./deploy "$(cat)"; }')"
expect_argv "plain step: secret on stdin of a subshell, substitution past a case pattern" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: printf %s "$T" | ( case x in a) :;; esac; ./deploy "$(cat)" )')"
expect_argv "plain step: secret on stdin of a case, substitution in a later arm" "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: printf %s "$T" | case x in a) :;; b) ./deploy "$(cat)";; esac')"
expect "plain step: loops and reads on a stdin that holds no secret" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          printf %s "$T" | tool login --password-stdin
          tool login <<< "$T"
          GH_TOKEN="$T" gh api user
          while read -r f; do ./lint "$f"; done < files.txt
          git ls-files | while IFS= read -r f; do ./lint "$f"; done
          tool login <<< "$T"; git ls-files | while read -r f; do ./lint "$f"; done
          GH_TOKEN="$T" gh api user | while read -r n; do ./lint "$n"; done
          while read -r n; do ./lint "$n"; done < <(GH_TOKEN="$T" gh api user)
          printf %s "$T" |
            tool login --password-stdin
          while read -r f; do ./lint "$f"; done
          while read -r f; do ./lint "$f"; done < <(git ls-files)
          mapfile -t a < <(git ls-files); ./lint "${a[@]}"
          IFS=: read -r a b < file; ./lint "$b"
          IFS=: read -r c d <<< "$PATH"; ./lint "$d"
          {
            read -r e
            ./lint "$e"
          } < file
          if read -r g; then ./lint "$g"; fi < file
          (
            cd d
            read -r i
            ./lint "$i"
          ) < file
          a=(1 2); n=$((1 + 2)); [[ "$n" =~ ^(1|3)$ ]] && read -r j < file; ./lint "$j"')"
expect "plain step: a read shielded from a loop's secret stdin by its own" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          while read -r h; do
            git ls-files | while read -r f; do ./lint "$f"; done
            while read -r k; do ./lint "$k"; done < files.txt
            read -r m < file; ./lint "$m"
          done <<< "$T"')"
expect "plain step: a secret read in a loop and used by builtins only" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          while read -r l; do printf "%s\n" "$l"; done <<< "$T" | tool login --password-stdin
          printf %s "$T" | while read -r l; do [[ -n "$l" ]] || exit 1; done
          while read -r l; do :; done<<<"$T"
          tool login<<<"$T"')"
expect "plain step: case arms with a pipe in one and a substitution in another" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          case "$M" in a) printf %s "$T" | tool login --password-stdin ;; b) ./deploy "$(date)" ;; esac
          case "$M" in
            a|b) printf %s "$T" | tool login --password-stdin ;;
            c) ./deploy "$(date)" ;;
          esac')"
expect "plain step: a copied ssh destination piped into a loop" 0 "$(wf_raw '      - env:
          H: ${{ secrets.host }}
        run: |
          R="deploy@$H"
          ssh "$R" ls | while read -r f; do ./lint "$f"; done')"
expect "plain step: secret itself as an ssh argument" 1 "$(wf_raw '      - env:
          K: ${{ secrets.ssh_key }}
        run: ssh -i "$K" host true')"
expect "plain step: secret copied, then in the ssh remote command" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: U="$T"; ssh host "deploy --token $U"')"
expect "plain step: secret copied, then in the rsync -e option" 1 "$(wf_raw '      - env:
          K: ${{ secrets.k }}
        run: |
          U="$K"
          rsync -e "ssh -i $U" a host:b')"
expect "plain step: secret copied, then in the value of rsync --rsh" 1 "$(wf_raw '      - env:
          K: ${{ secrets.k }}
        run: U="$K"; rsync --rsh "ssh -i $U" a host:b')"
expect "plain step: secret copied, then the value of a cluster ending in ssh -i" 1 "$(wf_raw '      - env:
          K: ${{ secrets.k }}
        run: U="$K"; ssh -vi "$U" host true')"
expect "plain step: secret copied, then the value of -p after an attached -iKEY" 1 "$(wf_raw '      - env:
          K: ${{ secrets.k }}
        run: U="$K"; ssh -ikey -p "$U" host true')"
expect "plain step: secret copied into the ssh remote command after -i with an attached value" 1 "$(wf_raw '      - env:
          H: ${{ secrets.h }}
        run: R="u@$H"; ssh -ikey_e host "echo $R"')"
expect "plain step: secret copied into an ssh destination that is not user@host" 1 "$(wf_raw '      - env:
          H: ${{ secrets.h }}
        run: R="u@$H"; ssh "$R/$R" true')"
expect "plain step: ssh destination built from secrets after attached option values" 0 "$(wf_raw '      - env:
          H: ${{ secrets.h }}
        run: R="u@$H"; ssh -vikey -oBatchMode=yes "$R" true')"
expect "plain step: secret copied by printf -v, then an argument" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: printf -v U %s "$T"; ./deploy "$U"')"
expect "plain step: ssh and rsync destinations built from secrets after an options array" 0 "$(wf_raw '      - env:
          H: ${{ secrets.ssh_host }}
        run: |
          R="deploy@${H}"
          ssh "${O[@]}" -p 22 "$R" true
          rsync -az -e "$CMD" -- f "${R}:/srv/"')"
expect "plain step: secret on a here-string, an ssh destination built from secrets" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
          H: ${{ secrets.ssh_host }}
        run: |
          tool login <<< "$T"
          dest="deploy@${H}"
          ssh "$dest" true')"
expect "plain step: secret on stdin, in a test, an assignment and an env prefix" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          [[ -n "$T" ]] || exit 1
          if [ -z "${T}" ]; then exit 1; fi
          printf %s "$T" | tool login --password-stdin
          auth="$(printf %s "$T" | base64)"
          GH_TOKEN="$T" gh api user
          cat > f <<EOF
          $T
          EOF')"
expect "plain step: only whether a secret is set, as an argument" 0 "$(wf_raw '      - env:
          HAVE: ${{ secrets.t != '"''"' }}
        run: ./x "$HAVE"')"
expect "plain step: an input named like a secret, as an argument" 0 "$(wf_raw '      - env:
          DB_PASSWORD: ${{ inputs.db_password }}
        run: ./setup --db-password "$DB_PASSWORD"')"
expect "plain step: secret through a command substitution as an argument" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: U="u@$T"; ./deploy "$(echo "$U")"')"
expect "plain step: secret copied out of a command substitution, then an argument" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: U="$(printf %s "$T" | base64)"; ./deploy "$U"')"
expect "plain step: secret hashed in a command substitution and kept" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: h="$(printf %s "$T" | sha256sum)"; echo "${h%% *}"')"
expect "plain step: arithmetic next to a copy in export" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: a="$(printf %s "$T" | base64)"; export N="$((1 + 1))" "V=basic ${a}"')"
expect "plain step: secret copied by declare -n, then an argument" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: declare -n R=T; ./deploy "$R"')"
expect "plain step: secret copied by printf -v with an attached name, then an argument" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: printf -vU %s "$T"; ./deploy "$U"')"
expect "plain step: secret copied by printf -v with a quoted name, then an argument" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: printf -v '\''U'\'' %s "$T"; ./deploy "$U"')"
expect "plain step: secret in a script piped into a shell" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: printf "./deploy %s" "$T" | bash')"
expect "plain step: secret read back by a command substitution from a pipe" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: printf %s "$T" | ./deploy "$(cat)"')"
expect "plain step: secret read back by a command substitution from a here-string" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: ./deploy "$(cat)" <<< "$T"')"
# A here-string feeds its own command only, and $(( )) is arithmetic; a
# substitution in a loop or group body reads the stdin of the whole loop.
expect "plain step: here-string, then a substitution in the next command" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: ./tool <<< "$T"; ./deploy "$(date)"')"
expect "plain step: secret on a pipe next to arithmetic" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: printf %s "$T" | ./tool --n $((1+2))')"
expect "plain step: secret on a loop's here-string read back in its body" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: while true; do ./deploy "$(cat)"; done <<< "$T"')"
expect "plain step: secret on a pipe read back by a subshell in \$((" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: printf %s "$T" | ./deploy $((cat) )')"
expect "plain step: secret on a pipe read back inside arithmetic" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: printf %s "$T" | ./deploy $(( $(cat) + 1 ))')"
expect "plain step: secret on a loop's here-string read back over lines" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          while true; do
            ./deploy "$(cat)"
          done <<< "$T"')"
expect "plain step: secret on a pipe that ends the line, read back on the next" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          printf %s "$T" |
            ./deploy "$(cat)"')"
expect "plain step: secret piped into a loop read back over lines" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          printf %s "$T" | while read -r _; do
            ./deploy "$(cat)"
          done')"
expect "plain step: secret on an outer loop read back in an inner one" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: while read -r a; do while read -r b; do ./deploy "$(cat)"; done; done<<<"$T"')"
expect "plain step: secret on an outer loop, substitution reads the inner file" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          printf %s "$T" | ./tool
          while read -r a; do
            while read -r b; do ./deploy "$(basename "$b")"; done < f
          done < list')"
expect "plain step: loop over a file, secret in a later here-string" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          while read -r f; do ./x "$(basename "$f")"; done < list
          ./tool <<< "$T"')"
expect "plain step: pipe into a substitution, then a secret in a separate command" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: echo hi | ./deploy "$(date)"; printf %s "$T" > "$RUNNER_TEMP/t"')"
expect "plain step: secret read back by a substitution, then another command" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: printf %s "$T" | ./deploy "$(cat)"; echo done')"
expect "plain step: secret piped into a group that reads it back" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: printf %s "$T" | { read -r _; ./deploy "$(cat)"; }')"
expect "plain step: secret copy next to a parameter alternate in one word" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: U="$T"; ./deploy "x${T:+a}$U"')"
expect "plain step: secret on a |& pipe read back by a substitution" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: printf %s "$T" |& ./deploy "$(cat)"')"
expect "plain step: secret from a process substitution read back by a substitution" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: ./deploy "$(cat)" < <(printf %s "$T")')"
expect "plain step: secret from a process substitution into a loop read back" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: while true; do ./deploy "$(cat)"; done < <(printf %s "$T")')"
expect "plain step: secret on stdin of a function that reads it back" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          f() { ./deploy "$(cat)"; }
          f <<< "$T"')"
expect "plain step: function with its brace on the next line, secret on stdin" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          f()
          {
            ./deploy "$(cat)"
          }
          f <<< "$T"')"
expect "plain step: function that calls a function that reads stdin back" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          f() { g; }
          g() { ./deploy "$(cat)"; }
          f <<< "$T"')"
expect "plain step: function called with an assignment prefix, secret on stdin" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          f() { ./deploy "$(cat)"; }
          X=1 f <<< "$T"')"
expect "plain step: process substitution over several lines read back" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          while true; do ./deploy "$(cat)"; done < <(
            printf %s "$T"
          )')"
expect "plain step: process substitution over several lines, no secret" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          while read -r l; do ./deploy "$(date)"; done < <(
            git ls-files
          )
          ./tool <<< "$T"')"
expect "plain step: a quoted <( leaves the next lines apart" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          echo "use <(" '"'"'<('"'"' "$(date)"
          ./tool <<< "$T"')"
expect "plain step: a <( in a comment leaves the next lines apart" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          ./x "$(date)" # see <(
          ./tool <<< "$T"')"
expect "plain step: a quoted ) inside a multi-line <( does not close it" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          while true; do ./deploy "$(cat)"; done < <(
            echo ")"
            printf %s "$T"
          )')"
expect "plain step: a <( left open at the end of the script is refused" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          ./tool < <(printf %s x
          ./other <<< "$T"')"
expect "plain step: a \$'...' string with \\' does not hide a <(" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          echo $'"'"'it\'"'"'s'"'"'; while true; do ./deploy "$(cat)"; done < <(
            printf %s "$T"
          )')"
expect "plain step: a quote over two lines does not hide a <(" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          echo "a
          b"; while true; do ./deploy "$(cat)"; done < <(
            printf %s "$T"
          )')"
expect "plain step: a \$( ) in double quotes has its own quotes" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          echo "$(printf '"'"'"'"'"')"; while true; do ./deploy "$(cat)"; done < <(
            printf %s "$T"
          )')"
expect "plain step: a backtick in double quotes has its own quotes" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          echo "`printf '"'"'"'"'"'`"; while true; do ./deploy "$(cat)"; done < <(
            printf %s "$T"
          )')"
expect "plain step: a # after ; starts a comment" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          ./x "$(date)";# see <(
          ./tool <<< "$T"')"
expect "plain step: a # after | starts a comment" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          ./x "$(date)" |# see <(
            cat
          ./tool <<< "$T"')"
expect "plain step: a pipe before a # comment feeds the next line" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          printf %s "$T" |# feed
            while read -r l; do ./x "$l"; done')"
expect "plain step: a # after the ) of \$( ) is text, and a <( after it opens" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          while true; do ./deploy "$(cat)"; done < x$(true)#<(
            printf %s "$T"
          )')"
expect "plain step: a # after the ) of a subshell or (( )) starts a comment" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          (./x "$(date)")#<(
          ((1))#<(
          ./tool <<< "$T"')"
expect "plain step: a quoted <<EOF opens no heredoc" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          echo "<<EOF" '"'"'<<EOF'"'"'
          ./x "$T"')"
expect "plain step: a <<EOF in a comment opens no heredoc" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          echo a # <<EOF
          ./x "$T"')"
expect "plain step: a <<EOF in a quote over two lines opens no heredoc" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          echo "<<EOF
          "; while true; do ./deploy "$(cat)"; done < <(
            printf %s "$T"
          )')"
expect "plain step: a quote left open at the end of the script is refused" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          ./tool < <(printf %s ")"
          ./other "$(cat)" <<< "$T"')"
expect "plain step: function with a substitution, secret on another command" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          f() { ./x "$(date)"; }
          f
          g() { ./tool; }
          g <<< "$T"')"
expect "plain step: a flag chosen by whether a secret is set" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: ./deploy ${T:+--token-from-env}')"
expect "plain step: a secret inside the alternate value of a parameter" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: ./deploy ${T:+"$T"}')"
expect "plain step: secret copy as the value of rsync --rsh" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: U="ssh -i $T"; rsync --rsh "$U" a host:b')"
expect "plain step: ssh destination quoted before an unquoted path" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: R="u@$T"; scp f "$R":/srv')"
expect "plain step: builtin printf of a secret" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: builtin printf %s "$T" | tool --password-stdin')"
expect "plain step: secret in a heredoc a shell runs" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          bash <<EOF
          ./deploy $T
          EOF')"
expect "plain step: secret in a heredoc fed to xargs" 1 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          xargs ./deploy <<EOF
          $T
          EOF')"
expect "plain step: secret in a data heredoc" 0 "$(wf_raw '      - env:
          T: ${{ secrets.t }}
        run: |
          tool login <<EOF
          $T
          EOF')"

expect "script run from the checkout after a build" 1 "$(wf "$checkout" "$isolate" "$build" '      - run: bash .ci-helpers-scripts/scripts/setup_rust.sh')"
expect "script run from a checkout moved under RUNNER_TEMP" 1 "$(wf "$checkout" "$isolate" '      - run: bash "$RUNNER_TEMP/ci-helpers-scripts/scripts/setup_php.sh"')"
expect "release upload from the publication checkout" 1 "$(wf "$build" '      - run: bash .ci-helpers-publication/scripts/github_release.sh')"
expect "isolate step not right after the checkout" 1 "$(wf "$checkout" "$build" "$isolate" "$use")"
expect "isolate step without an id" 1 "$(wf "$checkout" "${isolate/        id: ci_lib
/}" "$use")"
expect "git on the checkout after a caller step" 1 "$(wf "$checkout" "$isolate" "$build" '      - run: git -C .ci-helpers-scripts rev-parse HEAD')"
expect "git on the copy" 1 "$(wf "$checkout" "$isolate" '      - env:
          LIB: x
        run: git -C "$LIB" status')"
expect "git on the caller repo naming the checkout in a path" 0 "$(wf "$checkout" "$isolate" "      - run: printf '/.ci-helpers-scripts/' >> \"\$(git rev-parse --git-path info/exclude)\"")"
expect "use without the hash check" 1 "$(wf "$checkout" "$isolate" "${use/\[\[ \"\$now\" == \"\$LIB_HASH\" \]\] || exit 1/true}")"
expect "hash check without a fresh copy" 1 "$(wf "$checkout" "$isolate" "${use/\/bin\/cp -RP/cp -RP}")"
expect "script run straight from \$LIB" 1 "$(wf "$checkout" "$isolate" "${use/\$run_lib\/scripts/\$LIB\/scripts}")"
expect "script run through PATH bash" 1 "$(wf "$checkout" "$isolate" "${use/\/bin\/bash \"/bash \"}")"
expect "python script without -I" 1 "$(wf "$checkout" "$isolate" "${use/\/bin\/bash \"\$run_lib\/scripts\/setup_rust.sh\"/\/usr\/bin\/python3 \"\$run_lib\/scripts\/junit_summary.py\"}")"
expect "python script with -I" 0 "$(wf "$checkout" "$isolate" "${use/\/bin\/bash \"\$run_lib\/scripts\/setup_rust.sh\"/\/usr\/bin\/python3 -I \"\$run_lib\/scripts\/junit_summary.py\"}")"
expect "isolate through PATH bash" 1 "$(wf "$checkout" "${isolate/\/bin\/bash --noprofile --norc /bash }" "$use")"
expect "use step under shell: bash" 1 "$(wf "$checkout" "$isolate" "${use/$SH/shell: bash}")"
expect "isolate step under shell: bash" 1 "$(wf "$checkout" "${isolate/$SH/shell: bash}" "$use")"
expect "no BASH_FUNC_ guard" 1 "$(wf "$checkout" "$isolate" "${use/\*BASH_FUNC_\*/*NOPE*}")"
expect "xtrace left on" 1 "$(wf "$checkout" "$isolate" "${use/set +xv/true}")"
expect "env without -i" 1 "$(wf "$checkout" "$isolate" "${use/env -i PATH/env PATH}")"
expect "caller PATH as PATH" 1 "$(wf "$checkout" "$isolate" "${use/PATH=\/usr\/bin:\/bin/PATH=\"\$PATH\"}")"
expect "BASH_ENV passed through" 1 "$(wf "$checkout" "$isolate" "${use/RUST_TOOLCHAIN=\"\$RUST_TOOLCHAIN\"/BASH_ENV=\"\$BASH_ENV\"}")"
expect "SHELLOPTS passed through" 1 "$(wf "$checkout" "$isolate" "${use/RUST_TOOLCHAIN=\"\$RUST_TOOLCHAIN\"/SHELLOPTS=\"\$SHELLOPTS\"}")"
expect "GIT_DIR passed through" 1 "$(wf "$checkout" "$isolate" "${use/RUST_TOOLCHAIN=\"\$RUST_TOOLCHAIN\"/GIT_DIR=\"\$GIT_DIR\"}")"
expect "CI_HELPERS_ variable passed through" 1 "$(wf "$checkout" "$isolate" "${use/RUST_TOOLCHAIN=\"\$RUST_TOOLCHAIN\"/CI_HELPERS_RUN=\"\$CI_HELPERS_RUN\"}")"
expect "a name passed another's value" 1 "$(wf "$checkout" "$isolate" "${use/RUST_TOOLCHAIN=\"\$RUST_TOOLCHAIN\"/RUST_TOOLCHAIN=\"\$BASH_ENV\"}")"
expect "LIB_HASH not passed in" 1 "$(wf "$checkout" "$isolate" "${use/ LIB_HASH=\"\$LIB_HASH\"/}")"
expect "library code after the clean bash" 1 "$(wf "$checkout" "$isolate" "$use
          bash \"\$LIB/scripts/x.sh\"")"
late_cp="${use/          \/bin\/cp -RP \"\$LIB\/.\" \"\$run_lib\/\"
/}"
expect "hash compared before the copy is made" 1 "$(wf "$checkout" "$isolate" "${late_cp/          \/bin\/bash \"\$run_lib/          /bin/cp -RP \"\$LIB/.\" \"\$run_lib/\"
          /bin/bash \"\$run_lib}")"
expect "isolate step running more after the exec" 1 "$(wf "$checkout" "$isolate
          bash .ci-helpers-scripts/scripts/lib_isolate.sh" "$use")"
expect "use step without the PS4 blank" 1 "$(wf "$checkout" "$isolate" "${use/          PS4: \"\"
/}")"
expect "isolate step without the LD_PRELOAD blank" 1 "$(wf "$checkout" "${isolate/          LD_PRELOAD: \"\"
/}" "$use")"
expect "release step without the BASH_ENV blank" 1 "$(printf 'jobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n'; printf '%s\n' "$checkout" "$isolate" "$use" "${release/          BASH_ENV: \"\"
/}")"
expect "bash shell on a Windows runner" 0 "$(printf 'jobs:\n  j:\n    runs-on: windows-latest\n    steps:\n'; printf '%s\n' "$checkout" "${isolate/$SH/shell: bash}" "${use/$SH/shell: bash}" "${release/$SH/shell: bash}")"
expect "bare sh where runs-on is an expression" 0 "$(printf 'jobs:\n  j:\n    runs-on: ${{ inputs.runner }}\n    steps:\n'; printf '%s\n' "$checkout" "${isolate/$SH/shell: sh}" "${use/$SH/shell: sh}" "${release/$SH/shell: sh}")"
expect "/bin/sh where runs-on is an expression, which a Windows runner cannot start" 1 "$(printf 'jobs:\n  j:\n    runs-on: ${{ inputs.runner }}\n    steps:\n'; printf '%s\n' "$checkout" "$isolate" "$use" "$release")"
expect "sh shell on a Windows runner" 1 "$(printf 'jobs:\n  j:\n    runs-on: windows-latest\n    steps:\n'; printf '%s\n' "$checkout" "$isolate" "$use" "$release")"
expect "isolate passing an extra variable" 1 "$(wf "$checkout" "${isolate/WF_SHA=\"\$WF_SHA\"/WF_SHA=\"\$WF_SHA\" GIT_DIR=\"\$GIT_DIR\"}" "$use")"
expect "no always() step releases the read-only copy" 1 "$(wf_raw "$checkout" "$isolate" "$use")"
expect "hash check after the use" 1 "$(wf "$checkout" "$isolate" "${use/          now=x/          /bin/bash \"\$run_lib/scripts/setup_rust.sh\"}")"
expect "LIB from a caller-controlled step" 1 "$(wf "$checkout" "$isolate" "${use//steps.ci_lib/steps.build}")"
expect "LIB read from the hash output" 1 "$(wf "$checkout" "$isolate" "${use/outputs.lib/outputs.hash}")"
expect "LIB set by GITHUB_ENV, not the step env" 1 "$(wf "$checkout" "$isolate" '      - run: |
          [[ "$now" == "$LIB_HASH" ]] || exit 1
          bash "$LIB/scripts/setup_rust.sh"')"
expect "copy mounted into a container" 1 "$(wf "$checkout" "$isolate" '      - run: docker run --rm -v "$LIB":/lib alpine true')"
expect "checkout mounted into a container" 1 "$(wf "$checkout" "$isolate" '      - run: docker run --rm --volume "$PWD/.ci-helpers-scripts:/x" alpine true')"
expect "workspace mounted, not the library" 0 "$(wf "$checkout" "$isolate" '      - run: docker run --rm -v "$PWD":/src alpine true')"
expect "job container volume naming the copy" 1 "$(printf 'jobs:\n  j:\n    runs-on: ubuntu-latest\n    container:\n      image: alpine\n      volumes:\n        - /home/runner/work/_temp/ci-helpers-lib.x:/lib\n    steps:\n%s\n' "$build")"
expect "pins file read from the checkout through env" 1 "$(wf "$checkout" "$isolate" '      - env:
          PINS: ${{ github.workspace }}/.ci-helpers-actions/scanner-pins.env
        run: cat "$PINS"')"
expect "cache key hashing a checkout file" 1 "$(wf "$checkout" "$isolate" "      - uses: actions/cache/restore@0000000000000000000000000000000000000000
        with:
          key: k-\${{ hashFiles('.ci-helpers-scripts/toolchain-pins.env') }}")"

# Composite and node actions from a library checkout, and the git that
# verifies that checkout.
blanks=""
for k in BASH_ENV ENV SHELLOPTS BASHOPTS PS4 LD_PRELOAD LD_LIBRARY_PATH LD_AUDIT DYLD_INSERT_LIBRARIES \
    DYLD_LIBRARY_PATH DYLD_FRAMEWORK_PATH PYTHONPATH PYTHONSTARTUP PERL5LIB PERL5OPT RUBYOPT NODE_OPTIONS \
    ; do
  blanks+="          $k: \"\"
"
done
blanks="${blanks%
}"
pubco='      - uses: actions/checkout@0000000000000000000000000000000000000000
        with:
          repository: ${{ job.workflow_repository }}
          ref: ${{ job.workflow_sha }}
          path: .ci-helpers-publication
          persist-credentials: false'
pubverify="      - name: Verify publication action revision
        shell: /bin/bash --noprofile --norc -e -o pipefail {0}
        env:
          TRUSTED_SHA: \${{ job.workflow_sha }}
$blanks
        run: |
          git=; for g in /usr/bin/git /mingw64/bin/git.exe /clangarm64/bin/git.exe /cmd/git.exe; do if [[ -x \"\$g\" ]]; then git=\"\$g\"; break; fi; done; [[ -n \"\$git\" ]] || { echo \"::error::no git at a fixed path\"; exit 1; }
          genv=(/usr/bin/env -i PATH=/usr/bin:/bin); [[ ! -x /usr/bin/cygpath ]] || genv=(/usr/bin/env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_OBJECT_DIRECTORY -u GIT_COMMON_DIR -u GIT_CONFIG_PARAMETERS -u GIT_CONFIG_COUNT -u GIT_EXEC_PATH)
          [[ \"\$(\"\${genv[@]}\" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \"\$git\" -c core.fsmonitor= -c core.hooksPath=/dev/null -C .ci-helpers-publication rev-parse HEAD)\" == \"\$TRUSTED_SHA\" ]] || exit 1"
pubuse="      - uses: ./.ci-helpers-publication/.github/actions/publication-check
        env:
$blanks"
pubrm="      - name: Remove publication action checkout
        shell: /bin/sh -e {0}
        env:
$blanks
        run: /bin/rm -rf -- .ci-helpers-publication"
pinned='      - uses: actions/upload-artifact@0000000000000000000000000000000000000000'
expect "publication action right after its checked checkout" 0 "$(wf_raw "$build" "$pubco" "$pubverify" "$pubuse" "$pinned" "$pubuse")"
expect "publication action with no checkout" 1 "$(wf_raw "$build" "$pubuse")"
expect "publication action after a run step since its checkout" 1 "$(wf_raw "$pubco" "$pubverify" "$pubuse" "$build" "$pubuse")"
expect "publication action after a fresh checkout" 0 "$(wf_raw "$pubco" "$pubverify" "$pubuse" "$build" "$pubrm" "$pubco" "$pubverify" "$pubuse")"
expect "publication action without the env: blanks" 1 "$(wf_raw "$pubco" "$pubverify" '      - uses: ./.ci-helpers-publication/.github/actions/publication-check')"
expect "publication action without the NODE_OPTIONS blank" 1 "$(wf_raw "$pubco" "$pubverify" "${pubuse/NODE_OPTIONS: \"\"/NODE_OPTIONS_X: \"\"}")"
expect "verify through PATH git" 1 "$(wf_raw "$pubco" "${pubverify/\"\$git\" -c core.fsmonitor= -c core.hooksPath=\/dev\/null -C/git -C}" "$pubuse")"
expect "verify git without hooksPath off" 1 "$(wf_raw "$pubco" "${pubverify/ -c core.hooksPath=\/dev\/null/}" "$pubuse")"
expect "verify git reading the global config" 1 "$(wf_raw "$pubco" "${pubverify/ GIT_CONFIG_GLOBAL=\/dev\/null/}" "$pubuse")"
expect "verify git from a planted \$git" 1 "$(wf_raw "$pubco" "${pubverify/git=; for g in/git=git; for g in}" "$pubuse")"
expect "verify step under PATH bash" 1 "$(wf_raw "$pubco" "${pubverify/shell: \/bin\/bash --noprofile --norc -e -o pipefail \{0\}/shell: bash}" "$pubuse")"
expect "verify step without the PS4 blank" 1 "$(wf_raw "$pubco" "${pubverify/          PS4: \"\"
/}" "$pubuse")"
expect "verify step with an empty GIT_DIR, which stops git" 1 "$(wf_raw "$pubco" "${pubverify/          PS4: \"\"/          PS4: \"\"
          GIT_DIR: \"\"}" "$pubuse")"
expect "verify git outside the genv wrapper" 1 "$(wf_raw "$pubco" "${pubverify//\"\${genv\[@\]}\" /}" "$pubuse")"
expect "verify step without the genv line" 1 "$(wf_raw "$pubco" "${pubverify/genv=(*GIT_EXEC_PATH)
/}" "$pubuse")"
expect "use step under shell: sh, found through PATH" 1 "$(wf "$checkout" "$isolate" "${use/$SH/shell: sh}")"
expect "isolate step under shell: sh, found through PATH" 1 "$(wf "$checkout" "${isolate/$SH/shell: sh}" "$use")"
expect "step PATH restored without the trusted tools" 1 "$(wf "$checkout" "$isolate" "${use/. \"\$run_lib\/scripts\/lib_path.sh\"/export PATH=\"\$STEP_PATH\"}")"
expect "release step under shell: sh, found through PATH" 1 "$(wf_raw "$checkout" "$isolate" "$use" "${release/$SH/shell: sh}")"
expect "PATH set again after lib_path.sh" 1 "$(wf "$checkout" "$isolate" "${use/. \"\$run_lib\/scripts\/lib_path.sh\"/. \"\$run_lib/scripts/lib_path.sh\"
          export PATH=\"\$STEP_PATH\"}")"
tok='GH_TOKEN: ${{ github.token }}'
expect "a step holding a token without lib_path.sh secret" 1 "$(wf "$checkout" "$isolate" "${use/RUST_TOOLCHAIN: stable/$tok}")"
expect "a step holding a token with lib_path.sh secret" 0 "$(wf "$checkout" "$isolate" "${use/RUST_TOOLCHAIN: stable/$tok}" | sed 's|lib_path.sh"$|lib_path.sh" secret|')"
expect "library script without lib_path.sh" 1 "$(wf "$checkout" "$isolate" "${use/          . \"\$run_lib\/scripts\/lib_path.sh\"
/}")"
expect "trusted tools set after the script runs" 1 "$(wf "$checkout" "$isolate" "${use/          . \"\$run_lib\/scripts\/lib_path.sh\"
          \/bin\/bash \"\$run_lib\/scripts\/setup_rust.sh\"/          /bin/bash \"\$run_lib/scripts/setup_rust.sh\"
          . \"\$run_lib/scripts/lib_path.sh\"}")"
expect "verify step without the git= line" 1 "$(wf_raw "$pubco" "${pubverify/git=; for g in*no git at a fixed path\"; exit 1; \}
/}")"
expect "verify step also running git through PATH" 1 "$(wf_raw "$pubco" "$pubverify
          git status" "$pubuse")"

expect_action() {  # expect_action <name> <rc> <action yaml> [action dir]
  local name="$1" want="$2" rc=0 dir="${4:-x}"
  rm -rf "$work/r"; mkdir -p "$work/r/.github/actions/$dir"
  printf '%s\n' "$3" > "$work/r/.github/actions/$dir/action.yml"
  python3 "$gate" --root "$work/r" > "$work/out" 2>&1 || rc=$?
  [[ "$rc" == "$want" ]] || { echo "FAIL $name: exit $rc, expected $want"; cat "$work/out"; fail=1; }
}
act="runs:
  using: composite
  steps:
    - name: Install
      shell: /bin/bash --noprofile --norc -e -o pipefail {0}
      env:
        ACTION_PATH: \${{ github.action_path }}
${blanks//          /        }
      run: /bin/bash \"\$ACTION_PATH/../../../scripts/install_foxguard.sh\""
expect_action "composite step running a library script with the blanks" 0 "$act"
expect_action "composite step running a library script without the BASH_ENV blank" 1 "${act/        BASH_ENV: \"\"
/}"
expect_action "composite step under a bare bash" 1 "${act/shell: \/bin\/bash --noprofile --norc -e -o pipefail \{0\}/shell: bash}"
expect_action "composite step calling bash through PATH" 1 "${act/run: \/bin\/bash/run: bash}"
expect_action "composite PowerShell step without -NoProfile" 1 "${act/shell: \/bin\/bash --noprofile --norc -e -o pipefail \{0\}/shell: pwsh}" windows-sign
pwsh_sh="shell: pwsh -NoProfile -NonInteractive -Command \". '{0}'\""
expect_action "composite PowerShell step with -NoProfile" 0 "${act/shell: \/bin\/bash --noprofile --norc -e -o pipefail \{0\}/$pwsh_sh}" windows-sign
expect_action "cross-platform composite step under bash" 0 "${act/shell: \/bin\/bash --noprofile --norc -e -o pipefail \{0\}/shell: bash}" gitleaks-scan
expect_action "cross-platform composite step under /bin/bash" 1 "$act" gitleaks-scan
expect_action "composite step running a script by github.action_path without blanks" 1 'runs:
  using: composite
  steps:
    - shell: bash
      run: bash "${{ github.action_path }}/data-safety-scan.sh"'

python3 "$gate" --root "$root" > "$work/out" 2>&1 || { echo "FAIL the repository's workflows:"; cat "$work/out"; fail=1; }
# notify.yml hands the webhook to its script in the environment; the same
# workflow with the URL as an argument is refused.
rm -rf "$work/n"; mkdir -p "$work/n/.github/workflows"
sed 's|notify_webhook.py" send >>|notify_webhook.py" send "$WEBHOOK_URL" >>|' "$root/.github/workflows/notify.yml" > "$work/n/.github/workflows/notify.yml"
cmp -s "$root/.github/workflows/notify.yml" "$work/n/.github/workflows/notify.yml" && { echo "FAIL premise: the notify.yml edit did not apply"; fail=1; }
if python3 "$gate" --root "$work/n" > "$work/out" 2>&1 || ! grep -q 'passes WEBHOOK_URL to a command as an argument' "$work/out"; then
  echo "FAIL notify.yml with the webhook as an argument passed:"; cat "$work/out"; fail=1
fi

# lib_isolate.sh against a real git checkout. lib_hash is the listing and
# content hash every workflow step computes inline.
lib_hash() {
  (cd "$1" && export LC_ALL=C && { find . -type d -print0 | sort -z | xargs -0 printf 'd %s\n'; find . -type f -print0 | sort -z | xargs -0 sha256sum; } | sha256sum | cut -d' ' -f1)
}
iso="$root/scripts/lib_isolate.sh"
mk_checkout() {
  rm -rf "$work/ws"; mkdir -p "$work/ws/.ci-helpers-scripts/scripts" "$work/tmp"
  cp "$iso" "$work/ws/.ci-helpers-scripts/scripts/"
  printf 'echo hi\n' > "$work/ws/.ci-helpers-scripts/scripts/setup_x.sh"
  printf 'X=1\nTAURI_CLI_VERSION=9.8.7\n' > "$work/ws/.ci-helpers-scripts/toolchain-pins.env"
  git -C "$work/ws/.ci-helpers-scripts" -c init.defaultBranch=main init -q
  git -C "$work/ws/.ci-helpers-scripts" add -A
  git -C "$work/ws/.ci-helpers-scripts" -c user.name=t -c user.email=t@example.com commit -qm t
  # actions/checkout with a SHA ref leaves HEAD detached at that SHA.
  git -C "$work/ws/.ci-helpers-scripts" checkout -q --detach
  git -C "$work/ws/.ci-helpers-scripts" rev-parse HEAD
}
run_iso() {  # run_iso <sha> -> rc
  local sha="$1"
  (cd "$work/ws" && WF_SHA="$sha" RUNNER_TEMP="$work/tmp" GITHUB_OUTPUT="$work/gh_out" \
    bash .ci-helpers-scripts/scripts/lib_isolate.sh) > "$work/iso.out" 2>&1
}

sha="$(mk_checkout)"; : > "$work/gh_out"
if run_iso "$sha"; then
  lib="$(sed -n 's/^lib=//p' "$work/gh_out")"; hash="$(sed -n 's/^hash=//p' "$work/gh_out")"
  [[ -f "$lib/scripts/setup_x.sh" && -f "$lib/toolchain-pins.env" ]] || { echo "FAIL isolate: copy incomplete"; fail=1; }
  [[ ! -e "$work/ws/.ci-helpers-scripts" ]] || { echo "FAIL isolate: checkout left in the workspace"; fail=1; }
  [[ ! -w "$lib/scripts/setup_x.sh" ]] || { echo "FAIL isolate: copy is writable"; fail=1; }
  [[ ! -w "$lib/scripts" ]] || { echo "FAIL isolate: a directory of the copy is writable"; fail=1; }
  now="$(lib_hash "$lib")"
  [[ "$now" == "$hash" ]] || { echo "FAIL isolate: recorded hash $hash, recomputed $now"; fail=1; }
  chmod u+w "$lib/scripts/setup_x.sh"; echo 'echo pwned' >> "$lib/scripts/setup_x.sh"
  now="$(lib_hash "$lib")"
  [[ "$now" != "$hash" ]] || { echo "FAIL isolate: a rewritten script keeps the hash"; fail=1; }
else
  echo "FAIL isolate on a good checkout:"; cat "$work/iso.out"; fail=1
fi

sha="$(mk_checkout)"
run_iso "0000000000000000000000000000000000000000" && { echo "FAIL isolate accepted a checkout at another commit"; fail=1; }
run_iso "" && { echo "FAIL isolate accepted an empty job.workflow_sha"; fail=1; }

# A caller step that planted core.fsmonitor in the checkout's .git: the
# isolate step must not run it.
sha="$(mk_checkout)"
printf '#!/bin/sh\ntouch "%s/planted"\n' "$work" > "$work/fsm.sh"; chmod +x "$work/fsm.sh"
git -C "$work/ws/.ci-helpers-scripts" config core.fsmonitor "$work/fsm.sh"
run_iso "$sha" || { echo "FAIL isolate with a planted fsmonitor:"; cat "$work/iso.out"; fail=1; }
[[ ! -e "$work/planted" ]] || { echo "FAIL isolate ran a planted core.fsmonitor"; fail=1; }

# HEAD on a branch is not a commit pin: refused, though rev-parse would
# resolve it to the same SHA.
sha="$(mk_checkout)"
git -C "$work/ws/.ci-helpers-scripts" checkout -q main
run_iso "$sha" && { echo "FAIL isolate accepted a symbolic HEAD"; fail=1; }

# A .git file (gitdir: ...) or a symlinked HEAD points somewhere a caller
# chose: refused.
sha="$(mk_checkout)"
mv "$work/ws/.ci-helpers-scripts/.git" "$work/realgit"
printf 'gitdir: %s\n' "$work/realgit" > "$work/ws/.ci-helpers-scripts/.git"
run_iso "$sha" && { echo "FAIL isolate accepted a .git file"; fail=1; }
rm -rf "$work/realgit"
sha="$(mk_checkout)"
printf '%s\n' "$sha" > "$work/head"
rm "$work/ws/.ci-helpers-scripts/.git/HEAD"; ln -s "$work/head" "$work/ws/.ci-helpers-scripts/.git/HEAD"
run_iso "$sha" && { echo "FAIL isolate accepted a symlinked HEAD"; fail=1; }

# No git binary runs: on a Windows runner git.exe is not under /usr/bin and
# does not start under env -i, so a git call there fails every job.
if grep -vE '^[[:space:]]*#' "$iso" | grep -qE '(^|[[:space:];&|(/"])git([[:space:]"]|$)|\$\{?git\}?'; then
  echo "FAIL lib_isolate.sh runs git"; fail=1
fi

sha="$(mk_checkout)"
ln -s /etc/passwd "$work/ws/.ci-helpers-scripts/scripts/link.sh"
run_iso "$sha" && { echo "FAIL isolate accepted a symlink in scripts/"; fail=1; }

sha="$(mk_checkout)"
mkfifo "$work/ws/.ci-helpers-scripts/scripts/pipe"
run_iso "$sha" && { echo "FAIL isolate accepted a fifo in scripts/"; fail=1; }

# The real isolate and Setup Rust steps of tauri-release.yml (build-macos, a
# fixed runner, so the step names /bin/sh), run as the runner
# runs them: the caller's GITHUB_ENV first, then the step's own env: on top
# (it wins), then `sh -e <file>`; once with dash and once with bash --posix,
# which is sh on macOS. What a caller can set: BASH_ENV, ENV, SHELLOPTS=xtrace,
# BASHOPTS, PS4 with a command substitution, LD_PRELOAD (a real library that
# touches a canary when one can be built), GIT_DIR, a CI_HELPERS_* variable,
# git and bash shims first on PATH. None may run or reach the library code.
# The release job's Create GitHub Release step (github_release.sh, with
# GH_TOKEN) runs through the same harness as `release`.
python3 - "$root/.github/workflows" "$work" <<'PY'
import pathlib, sys, yaml
wf = pathlib.Path(sys.argv[1])
out = pathlib.Path(sys.argv[2])
for fname, job, nm, tag in (("tauri-release.yml", "build-macos", "Isolate ci-helpers scripts", "isolate"),
                            ("tauri-release.yml", "build-macos", "Setup Rust and universal targets", "use"),
                            ("create-github-release.yml", "release", "Create GitHub Release", "release")):
    for st in yaml.safe_load((wf / fname).read_text())["jobs"][job]["steps"]:
        if st.get("name") == nm:
            (out / f"step-{tag}.sh").write_text(st["run"])
            (out / f"shell-{tag}").write_text(str(st.get("shell") or ""))
            blanks = [k for k, v in (st.get("env") or {}).items() if v == ""]
            (out / f"blanks-{tag}").write_text("".join(f"{k}=\n" for k in blanks))
PY
for tag in isolate use release; do
  [[ -s "$work/step-$tag.sh" ]] || { echo "FAIL: no $tag step to run"; fail=1; }
done
mkdir -p "$work/shim"
# A caller's GITHUB_PATH entry: a shell the runner could pick for the step,
# and tools a library script calls by name.
for t in sh bash; do
  printf '#!/bin/sh\ntouch "%s/canary-shim"\nexec /bin/%s "$@"\n' "$work" "$t" > "$work/shim/$t"; chmod +x "$work/shim/$t"
done
for t in git curl gh tar; do
  printf '#!/bin/sh\ntouch "%s/canary-shim"\nexec /usr/bin/%s "$@"\n' "$work" "$t" > "$work/shim/$t"; chmod +x "$work/shim/$t"
done
printf 'touch "%s/canary-bashenv"\n' "$work" > "$work/bashenv.sh"
preload=""
if command -v cc >/dev/null 2>&1; then
  printf '#include <stdio.h>\n__attribute__((constructor)) static void c(void) { FILE *f = fopen("%s/canary-preload", "w"); if (f) fclose(f); }\n' "$work" > "$work/canary.c"
  cc -shared -fPIC -o "$work/canary.so" "$work/canary.c" 2>/dev/null && preload="$work/canary.so"
fi
if [[ -n "$preload" ]]; then
  LD_PRELOAD="$preload" /bin/true
  [[ -e "$work/canary-preload" ]] || { echo "FAIL premise: the LD_PRELOAD canary does not fire"; fail=1; preload=""; }
  rm -f "$work/canary-preload"
else
  echo "note: no C compiler; LD_PRELOAD is checked by presence only"
fi
# The runner finds the step's shell the way WhichUtil.Which does: an
# absolute path as is, a bare name on the PATH with the GITHUB_PATH entries
# first. `sh` would be the caller's shim.
runner_shell() {  # runner_shell <tag> -> the command the runner starts
  local s f
  case "$1" in isolate) f=isolate ;; use) f=use ;; release|argv) f=release ;; verify) f=verify ;; *) return 1 ;; esac
  s="$(< "$work/shell-$f")"; s="${s%% *}"
  if [[ "$s" == /* ]]; then echo "$s"; else PATH="$work/shim:$PATH" command -v "$s"; fi
}
step_as_runner() {  # step_as_runner <tag> <shell...> -- <extra env...>
  local tag="$1"; shift
  local -a sh=() extra=() blanks=()
  while [[ "$1" != -- ]]; do sh+=("$1"); shift; done; shift
  extra=("$@")
  mapfile -t blanks < "$work/blanks-${tag/argv/release}"
  # The binary the runner would start, with the arguments of the variant.
  [[ "$(runner_shell "$tag")" == "/bin/sh" ]] || sh[0]="$(runner_shell "$tag")"
  env PATH="$work/shim:$PATH" BASH_ENV="$work/bashenv.sh" ENV="$work/bashenv.sh" \
    SHELLOPTS=xtrace BASHOPTS=extdebug PS4='$(touch "$HOME/canary-ps4")+TRACE ' \
    LD_PRELOAD="${preload:-$work/none.so}" GIT_DIR="$work/nowhere" CI_HELPERS_RUN=pwned \
    "${extra[@]}" "${blanks[@]}" "${sh[@]}" "$work/step-$tag.sh"
}
printf '#!/usr/bin/env bash\nenv > "%s/script-env"\nset -o > "%s/script-opts"\nfor t in git curl tar; do command -v "$t"; done > "%s/script-tools"\n' "$work" "$work" "$work" > "$work/stub-setup_rust.sh"
for shell in "/bin/sh -e" "/bin/bash --posix -e"; do
  read -r -a shv <<< "$shell"
  rm -f "$work"/canary-* "$work/script-env" "$work/script-opts"
  sha="$(mk_checkout)"
  cp "$work/stub-setup_rust.sh" "$work/ws/.ci-helpers-scripts/scripts/setup_rust.sh"
  cp "$work/stub-setup_rust.sh" "$work/ws/.ci-helpers-scripts/scripts/github_release.sh"
  cp "$root/scripts/lib_path.sh" "$work/ws/.ci-helpers-scripts/scripts/lib_path.sh"
  git -C "$work/ws/.ci-helpers-scripts" add -A
  git -C "$work/ws/.ci-helpers-scripts" -c user.name=t -c user.email=t@example.com commit -qm stub
  sha="$(git -C "$work/ws/.ci-helpers-scripts" rev-parse HEAD)"
  : > "$work/gh_out"
  (cd "$work/ws" && step_as_runner isolate "${shv[@]}" -- WF_SHA="$sha" RUNNER_TEMP="$work/tmp" \
    GITHUB_OUTPUT="$work/gh_out" HOME="$work") > "$work/iso.out" 2>&1 \
    || { echo "FAIL [$shell] the isolate step as the runner runs it:"; cat "$work/iso.out"; fail=1; }
  lib="$(sed -n 's/^lib=//p' "$work/gh_out")"; hash="$(sed -n 's/^hash=//p' "$work/gh_out")"
  (cd "$work" && step_as_runner use "${shv[@]}" -- LIB="$lib" LIB_HASH="$hash" RUST_TOOLCHAIN=stable \
    RUNNER_TEMP="$work/tmp" HOME="$work" GITHUB_OUTPUT="$work/use_out") > "$work/use.out" 2>&1 \
    || { echo "FAIL [$shell] the Setup Rust step as the runner runs it:"; cat "$work/use.out"; fail=1; }
  grep -qx 'tauri_cli_version=9.8.7' "$work/use_out" 2>/dev/null || { echo "FAIL [$shell] the Setup Rust step did not output the pinned tauri-cli version"; fail=1; }
  [[ -f "$work/script-env" ]] || { echo "FAIL [$shell] the library script did not run"; fail=1; }
  for v in BASH_ENV ENV SHELLOPTS BASHOPTS PS4 LD_PRELOAD GIT_DIR CI_HELPERS_RUN; do
    ! grep -q "^$v=" "$work/script-env" 2>/dev/null || { echo "FAIL [$shell] $v reached the library script"; fail=1; }
  done
  grep -q '^RUST_TOOLCHAIN=stable$' "$work/script-env" 2>/dev/null || { echo "FAIL [$shell] a named variable did not reach the library script"; fail=1; }
  ! grep -q "^$work/shim/" "$work/script-tools" 2>/dev/null || { echo "FAIL [$shell] a GITHUB_PATH entry shadowed a tool the library script calls:"; cat "$work/script-tools"; fail=1; }
  grep -q '^/.*/git$' "$work/script-tools" 2>/dev/null || { echo "FAIL [$shell] the library script found no git"; fail=1; }
  for c in bashenv ps4 preload shim; do
    [[ ! -e "$work/canary-$c" ]] || { echo "FAIL [$shell] the $c canary fired in the isolate or Setup Rust step"; fail=1; }
  done
  rm -f "$work/script-env" "$work/script-tools"
  (cd "$work" && step_as_runner release "${shv[@]}" -- LIB="$lib" LIB_HASH="$hash" GH_TOKEN=t TAG_NAME=v1 \
    RELEASE_NAME=v1 BODY_PATH= PRERELEASE=false MAKE_LATEST=true RUNNER_TEMP="$work/tmp" HOME="$work") > "$work/rel.out" 2>&1 \
    || { echo "FAIL [$shell] the Create GitHub Release step as the runner runs it:"; cat "$work/rel.out"; fail=1; }
  grep -q '^GH_TOKEN=t$' "$work/script-env" 2>/dev/null || { echo "FAIL [$shell] github_release.sh did not run with GH_TOKEN"; fail=1; }
  for v in BASH_ENV ENV SHELLOPTS BASHOPTS PS4 LD_PRELOAD GIT_DIR CI_HELPERS_RUN; do
    ! grep -q "^$v=" "$work/script-env" 2>/dev/null || { echo "FAIL [$shell] $v reached github_release.sh"; fail=1; }
  done
  ! grep -q "^$work/shim/" "$work/script-tools" 2>/dev/null || { echo "FAIL [$shell] a GITHUB_PATH entry shadowed a tool github_release.sh calls"; fail=1; }
  grep -q '^xtrace[[:space:]]*off' "$work/script-opts" 2>/dev/null || { echo "FAIL [$shell] xtrace reached the library script"; fail=1; }
  ! grep -q 'TRACE' "$work/iso.out" "$work/use.out" || { echo "FAIL [$shell] a step traced its commands"; fail=1; }
  for c in bashenv ps4 preload shim; do
    [[ ! -e "$work/canary-$c" ]] || { echo "FAIL [$shell] the $c canary fired"; fail=1; }
  done
  # The token never becomes an argument: every env and the bash that starts
  # it record their own /proc/self/cmdline, and none may hold the value. The
  # step is the real one, with only those two paths pointed at the recorders.
  if [[ -r /proc/self/cmdline ]]; then
    tok="tok-375-$$-$RANDOM"
    rm -rf "$work/argv"; mkdir -p "$work/argv"; rm -f "$work/script-env"
    for t in env bash; do
      d=/usr/bin; [[ "$t" == env ]] || d=/bin
      printf '#!/bin/sh\n/usr/bin/tr "\\000" " " < /proc/$$/cmdline >> "%s/argv/seen"; echo >> "%s/argv/seen"\nexec %s/%s "$@"\n' \
        "$work" "$work" "$d" "$t" > "$work/argv/$t"
      chmod +x "$work/argv/$t"
    done
    sed -e "s#/usr/bin/env #$work/argv/env #g" -e "s#^exec /bin/bash #exec $work/argv/bash #" "$work/step-release.sh" > "$work/step-argv.sh"
    (cd "$work" && step_as_runner argv "${shv[@]}" -- A-B=1 LIB="$lib" LIB_HASH="$hash" GH_TOKEN="$tok" TAG_NAME=v1 \
      RELEASE_NAME=v1 BODY_PATH= PRERELEASE=false MAKE_LATEST=true RUNNER_TEMP="$work/tmp" HOME="$work") > "$work/rel.out" 2>&1 \
      || { echo "FAIL [$shell] the Create GitHub Release step with recorded argv:"; cat "$work/rel.out"; fail=1; }
    grep -q -- '-u' "$work/argv/seen" 2>/dev/null || grep -q -- ' -i ' "$work/argv/seen" 2>/dev/null \
      || { echo "FAIL premise [$shell] no env stage was recorded"; fail=1; }
    ! grep -qF -- "$tok" "$work/argv/seen" 2>/dev/null \
      || { echo "FAIL [$shell] GH_TOKEN's value is in the argv of the env stage"; fail=1; }
    grep -qx "GH_TOKEN=$tok" "$work/script-env" 2>/dev/null || { echo "FAIL [$shell] GH_TOKEN did not reach github_release.sh by the environment"; fail=1; }
    ! grep -q '^A-B=' "$work/script-env" 2>/dev/null || { echo "FAIL [$shell] a variable with an invalid name reached github_release.sh"; fail=1; }
    # Fail closed: an env -0 that fails, or lists nothing, must stop the
    # step, not let the whole environment through.
    for mode in fail empty; do
      if [[ "$mode" == fail ]]; then act='exit 1'; else act='exit 0'; fi
      printf '#!/bin/sh\n[ "$1" != -0 ] || %s\nexec /usr/bin/env "$@"\n' "$act" > "$work/argv/env"
      rm -f "$work/script-env"
      (cd "$work" && step_as_runner argv "${shv[@]}" -- LIB="$lib" LIB_HASH="$hash" GH_TOKEN="$tok" TAG_NAME=v1 \
        RELEASE_NAME=v1 BODY_PATH= PRERELEASE=false MAKE_LATEST=true RUNNER_TEMP="$work/tmp" HOME="$work") > "$work/rel.out" 2>&1 \
        && { echo "FAIL [$shell] the step ran when env -0 did $mode"; fail=1; }
      grep -q 'could not list the environment' "$work/rel.out" || { echo "FAIL [$shell] no refusal when env -0 did $mode:"; cat "$work/rel.out"; fail=1; }
      [[ ! -e "$work/script-env" ]] || { echo "FAIL [$shell] github_release.sh ran when env -0 did $mode"; fail=1; }
    done
  fi
  # The envelope alone, without the env: blanks: still nothing reaches the
  # library script, though the outer shell may have read them.
  rm -f "$work/script-env"
  (cd "$work" && env SHELLOPTS=xtrace GIT_DIR="$work/nowhere" CI_HELPERS_RUN=pwned LIB="$lib" LIB_HASH="$hash" \
    RUST_TOOLCHAIN=stable RUNNER_TEMP="$work/tmp" HOME="$work" "${shv[@]}" "$work/step-use.sh") > "$work/use.out" 2>&1 || true
  for v in SHELLOPTS GIT_DIR CI_HELPERS_RUN; do
    ! grep -q "^$v=" "$work/script-env" 2>/dev/null || { echo "FAIL [$shell] $v crossed the env -i envelope"; fail=1; }
  done
done

# The real Verify step of release-upload.yml, as the runner runs it, after
# a caller step set GIT_DIR, BASH_ENV and a git and bash shim on PATH and
# planted core.fsmonitor and a hook in the checkout: it must still accept
# the right commit, refuse a wrong one, and run none of them.
python3 - "$root/.github/workflows/release-upload.yml" "$work" <<'PY'
import pathlib, sys, yaml
out = pathlib.Path(sys.argv[2])
for st in yaml.safe_load(pathlib.Path(sys.argv[1]).read_text())["jobs"]["upload"]["steps"]:
    if st.get("name") == "Verify publication action revision":
        (out / "step-verify.sh").write_text(st["run"])
        (out / "shell-verify").write_text(str(st.get("shell") or ""))
        (out / "blanks-verify").write_text("".join(f"{k}=\n" for k, v in (st.get("env") or {}).items() if v == ""))
        break
PY
[[ -s "$work/step-verify.sh" ]] || { echo "FAIL: release-upload.yml has no Verify publication action revision step"; fail=1; }
sha="$(mk_checkout)"
mv "$work/ws/.ci-helpers-scripts" "$work/ws/.ci-helpers-publication"
git -C "$work/ws/.ci-helpers-publication" config core.fsmonitor "$work/fsm.sh"
printf '#!/bin/sh\ntouch "%s/planted"\n' "$work" > "$work/ws/.ci-helpers-publication/.git/hooks/post-checkout"
chmod +x "$work/ws/.ci-helpers-publication/.git/hooks/post-checkout"
git -C "$work/ws" -c init.defaultBranch=main init -q
rm -f "$work"/canary-* "$work/planted"
verify_sh="$(runner_shell verify)"
read -r -a verify_args <<< "$(cut -d' ' -f2- "$work/shell-verify" | sed 's/{0}//')"
mapfile -t verify_blanks < "$work/blanks-verify"
(cd "$work/ws" && env PATH="$work/shim:$PATH" GIT_DIR="$work/nowhere" BASH_ENV="$work/bashenv.sh" TRUSTED_SHA="$sha" \
  HOME="$work" "${verify_blanks[@]}" "$verify_sh" "${verify_args[@]}" "$work/step-verify.sh") > "$work/verify.out" 2>&1 \
  || { echo "FAIL the Verify step refused the right commit:"; cat "$work/verify.out"; fail=1; }
(cd "$work/ws" && env PATH="$work/shim:$PATH" TRUSTED_SHA=0000000000000000000000000000000000000000 \
  HOME="$work" "${verify_blanks[@]}" "$verify_sh" "${verify_args[@]}" "$work/step-verify.sh") > "$work/verify.out" 2>&1 \
  && { echo "FAIL the Verify step accepted another commit"; fail=1; }
for c in "$work/canary-shim" "$work/canary-bashenv" "$work/planted"; do
  [[ ! -e "$c" ]] || { echo "FAIL the Verify step ran $(basename "$c")"; fail=1; }
done
(cd "$work/ws" && env TRUSTED_SHA="$sha" HOME="$work" "${verify_blanks[@]}" "$verify_sh" "${verify_args[@]}" \
  "$work/step-verify.sh") > "$work/verify.out" 2>&1 || { echo "FAIL the Verify step on a clean runner:"; cat "$work/verify.out"; fail=1; }
grep -qx '/.ci-helpers-publication/' "$work/ws/.git/info/exclude" \
  || { echo "FAIL the Verify step no longer keeps the checkout out of the caller's git status"; fail=1; }

# Caller code can rewrite the workspace .git before Verify runs. Each
# planted redirect inside a real .git dir must fail the step and leave
# the target untouched.
verify_planted() {  # verify_planted <label>; the target file is in $planted_target
  local before; before="$(cat "$planted_target" 2>/dev/null || true)"
  (cd "$work/ws" && env TRUSTED_SHA="$sha" HOME="$work" CDPATH="$work/cdp" "${verify_blanks[@]}" "$verify_sh" "${verify_args[@]}" \
    "$work/step-verify.sh") > "$work/verify.out" 2>&1 && { echo "FAIL the Verify step accepted $1"; fail=1; }
  [[ "$(cat "$planted_target" 2>/dev/null || true)" == "$before" ]] || { echo "FAIL the Verify step wrote through $1"; fail=1; }
  grep -q '^::error::.*refusing' "$work/verify.out" || { echo "FAIL the Verify step did not refuse $1 by name:"; cat "$work/verify.out"; fail=1; }
}
reset_ws_git() { rm -rf "$work/ws/.git" "$work/elsewhere" "$work/victim"; git -C "$work/ws" -c init.defaultBranch=main init -q; }
reset_ws_git; git -c init.defaultBranch=main init -q --bare "$work/elsewhere"; : > "$work/elsewhere/info/exclude"
printf '%s\n' "$work/elsewhere" > "$work/ws/.git/commondir"
planted_target="$work/elsewhere/info/exclude"; verify_planted "a planted .git/commondir"
reset_ws_git; printf 'keep\n' > "$work/victim"; rm -f "$work/ws/.git/info/exclude"
ln -s "$work/victim" "$work/ws/.git/info/exclude"
planted_target="$work/victim"; verify_planted "a symlinked .git/info/exclude"
reset_ws_git; printf 'keep\n' > "$work/victim"; rm -rf "$work/ws/.git/info"; mkdir -p "$work/elsewhere"
ln -s "$work/elsewhere" "$work/ws/.git/info"; ln -s "$work/victim" "$work/elsewhere/exclude"
planted_target="$work/victim"; verify_planted "a symlinked .git/info"
reset_ws_git; printf 'keep\n' > "$work/victim"; rm -f "$work/ws/.git/info/exclude"
ln "$work/victim" "$work/ws/.git/info/exclude"
planted_target="$work/victim"; verify_planted "a hard-linked .git/info/exclude"
# A .git that is a gitdir: file (worktree, submodule) or a symlink is not
# an attack sign: the step warns, writes nothing and still passes.
verify_skipped() {  # verify_skipped <label>; the target file is in $planted_target
  local before; before="$(cat "$planted_target" 2>/dev/null || true)"
  (cd "$work/ws" && env TRUSTED_SHA="$sha" HOME="$work" "${verify_blanks[@]}" "$verify_sh" "${verify_args[@]}" \
    "$work/step-verify.sh") > "$work/verify.out" 2>&1 || { echo "FAIL the Verify step failed on $1:"; cat "$work/verify.out"; fail=1; }
  [[ "$(cat "$planted_target" 2>/dev/null || true)" == "$before" ]] || { echo "FAIL the Verify step wrote through $1"; fail=1; }
  grep -q '^::warning::.git is not a plain directory' "$work/verify.out" || { echo "FAIL the Verify step did not warn on $1:"; cat "$work/verify.out"; fail=1; }
  ! grep -rqs '/.ci-helpers-publication/' "$work/ws/.git" "$work/elsewhere" || { echo "FAIL the Verify step wrote an exclude entry for $1"; fail=1; }
}
reset_ws_git; mv "$work/ws/.git" "$work/elsewhere"; printf 'gitdir: %s\n' "$work/elsewhere" > "$work/ws/.git"
planted_target="$work/elsewhere/info/exclude"; verify_skipped "a .git file"
reset_ws_git; mv "$work/ws/.git" "$work/elsewhere"; ln -s "$work/elsewhere" "$work/ws/.git"
planted_target="$work/elsewhere/info/exclude"; verify_skipped "a symlinked .git"
# A caller can export CDPATH; a planted commondir that CDPATH matches must still be refused.
reset_ws_git; rm -rf "$work/cdp"; git -c init.defaultBranch=main init -q --bare "$work/cdp/.git"; : > "$work/cdp/.git/info/exclude"
printf '%s\n' "$work/cdp/.git" > "$work/ws/.git/commondir"
planted_target="$work/cdp/.git/info/exclude"; verify_planted "a commondir matched by CDPATH"
reset_ws_git; rm -f "$work/ws/.git/info/exclude"
(cd "$work/ws" && env TRUSTED_SHA="$sha" HOME="$work" "${verify_blanks[@]}" "$verify_sh" "${verify_args[@]}" \
  "$work/step-verify.sh") > "$work/verify.out" 2>&1 || { echo "FAIL the Verify step with no exclude file:"; cat "$work/verify.out"; fail=1; }
grep -qx '/.ci-helpers-publication/' "$work/ws/.git/info/exclude" \
  || { echo "FAIL the Verify step did not create a missing exclude file"; fail=1; }
# A .git dir git cannot read fails the step by name, not with a bare git error.
reset_ws_git; rm -rf "$work/ws/.git"; mkdir "$work/ws/.git"; planted_target="$work/ws/.git/info/exclude"; verify_planted "a .git dir git cannot read"
reset_ws_git; rm -rf "$work/ws/.git/info"; : > "$work/ws/.git/info"; planted_target="$work/ws/.git/info"; verify_planted "a .git/info that is a file"
reset_ws_git
# Every copy of the step resolves the exclude path with the hardened git.
if grep -rn '"\$git" rev-parse --git-' "$root/.github/workflows"; then
  echo "FAIL a workflow resolves the caller's .git with unhardened git (above)"; fail=1
fi

# The scripts that hold a token, password or licence run with
# `lib_path.sh secret`: every tool they call by name must resolve to the
# trusted links, /usr/bin or /bin, with a hostile entry for each of those
# names first on the step's PATH.
mkdir -p "$work/hostile" "$work/seclib/scripts"
cp "$root/scripts/lib_path.sh" "$work/seclib/scripts/"
for s in github_release docker_login unity_test wp_org_deploy ssh_deploy fly_deploy vercel_deploy netlify_deploy aws_deploy gcp_deploy azure_deploy alicloud_deploy render_deploy railway_deploy npm_publish artifactory_publish docs_refresh; do
  names="$(python3 "$root/tests/secret_script_tools.py" < "$root/scripts/$s.sh")"
  for need in github_release:gh docker_login:docker unity_test:docker wp_org_deploy:svn ssh_deploy:ssh ssh_deploy:rsync fly_deploy:mktemp vercel_deploy:mktemp netlify_deploy:mktemp aws_deploy:mktemp gcp_deploy:mktemp azure_deploy:mktemp alicloud_deploy:mktemp render_deploy:mktemp railway_deploy:mktemp npm_publish:python3 npm_publish:mktemp artifactory_publish:mktemp docs_refresh:git docs_refresh:tar docs_refresh:mktemp; do
    [[ "${need%%:*}" != "$s" ]] || grep -qx "${need#*:}" <<< "$names" \
      || { echo "FAIL premise: no ${need#*:} found in $s.sh by the tool lister"; fail=1; }
  done
  for n in $names; do
    printf '#!/bin/sh\ntouch "%s/canary-hostile"\n' "$work" > "$work/hostile/$n"; chmod +x "$work/hostile/$n"
  done
  # shellcheck disable=SC2030,SC2031
  bad="$(run_lib="$work/seclib" STEP_PATH="$work/hostile:$PATH" names="$names" HOSTPATH="$PATH" /bin/bash --noprofile --norc -c '
    set -euo pipefail
    rm -rf "$run_lib/.trusted-bin"
    . "$run_lib/scripts/lib_path.sh" secret
    for n in $names; do
      PATH="$HOSTPATH" command -v "$n" >/dev/null 2>&1 || continue   # not a tool on this host
      case "$(type -t "$n")" in builtin|keyword|function) continue ;; esac
      p="$(command -v "$n" || true)"
      case "$p" in "$run_lib/.trusted-bin/"*|/usr/bin/*|/bin/*) ;; *) echo "$n -> ${p:-not found}" ;; esac
    done')" || { echo "FAIL lib_path.sh secret did not load"; fail=1; }
  [[ -z "$bad" ]] || { echo "FAIL $s.sh under lib_path.sh secret calls a tool outside the trusted set:"; echo "$bad"; fail=1; }
  chmod -R u+w "$work/seclib"; rm -rf "$work/seclib/.trusted-bin"
done

# An exported function survives into bash and can shadow a builtin. Where
# sh is bash (macOS, Git Bash on Windows) the step sees it and refuses;
# where sh is dash (Ubuntu) dash drops it, and it must not run either way.
(cd "$work" && env 'BASH_FUNC_cd%%=() { touch "$HOME/func-ran"; }' LIB="$lib" LIB_HASH="$hash" HOME="$work" \
  /bin/bash --posix -e "$work/step-use.sh") > "$work/use.out" 2>&1 \
  && { echo "FAIL the step ran with an exported function under bash as sh"; fail=1; }
grep -q 'exported shell function' "$work/use.out" || { echo "FAIL no BASH_FUNC_ refusal under bash as sh:"; cat "$work/use.out"; fail=1; }
(cd "$work" && env 'BASH_FUNC_cd%%=() { touch "$HOME/func-ran"; }' LIB="$lib" LIB_HASH="$hash" RUST_TOOLCHAIN=stable GITHUB_OUTPUT="$work/use_out" \
  RUNNER_TEMP="$work/tmp" HOME="$work" /bin/sh -e "$work/step-use.sh") > "$work/use.out" 2>&1 \
  || { echo "FAIL the step under dash with an exported function:"; cat "$work/use.out"; fail=1; }
[[ ! -e "$work/func-ran" ]] || { echo "FAIL the exported function ran"; fail=1; }

# A runner variable the step's script reads must survive the clean
# environment: github_release.sh read GITHUB_REPOSITORY, no step kept it.
expect_lib() {  # expect_lib <name> <rc> <yaml>: with scripts/setup_rust.sh reading GITHUB_REPOSITORY
  local name="$1" want="$2" rc=0
  rm -rf "$work/r"; mkdir -p "$work/r/.github/workflows" "$work/r/scripts"
  printf '%s\n' "$3" > "$work/r/.github/workflows/w.yml"
  printf '#!/bin/bash\nrepo="${GITHUB_REPOSITORY:-}"\nd="$(dirname "$0")"\nsource "$d/helper.sh"\n' > "$work/r/scripts/setup_rust.sh"
  printf '#!/bin/bash\necho "$GITHUB_JOB"\nGITHUB_LOCAL=1; echo "$GITHUB_LOCAL $GITHUB_TOKEN"\n' > "$work/r/scripts/helper.sh"
  python3 "$gate" --root "$work/r" > "$work/out" 2>&1 || rc=$?
  [[ "$rc" == "$want" ]] || { echo "FAIL $name: exit $rc, expected $want"; cat "$work/out"; fail=1; }
}
runner_use="${use/RUST_TOOLCHAIN=\"\$RUST_TOOLCHAIN\" \\/RUST_TOOLCHAIN=\"\$RUST_TOOLCHAIN\" GITHUB_REPOSITORY=\"\$GITHUB_REPOSITORY\" GITHUB_JOB=\"\$GITHUB_JOB\" \\}"
runner_keep="${keep_use/RUST_TOOLCHAIN GH_TOKEN/RUST_TOOLCHAIN GH_TOKEN GITHUB_REPOSITORY GITHUB_JOB}"
[[ "$runner_use" != "$use" && "$runner_keep" != "$keep_use" ]] || { echo "FAIL premise: the runner fixtures did not change"; fail=1; }
expect_lib "script reads GITHUB_REPOSITORY, env -i list drops it" 1 "$(wf "$checkout" "$isolate" "$use")"
expect_lib "script reads GITHUB_REPOSITORY, keep list drops it" 1 "$(wf "$checkout" "$isolate" "$keep_use")"
expect_lib "only the helper's GITHUB_JOB is dropped" 1 "$(wf "$checkout" "$isolate" "${runner_use/ GITHUB_JOB=\"\$GITHUB_JOB\"/}")"
grep -q 'reads GITHUB_JOB' "$work/out" || { echo "FAIL the gate did not follow scripts/helper.sh"; fail=1; }
expect_lib "env -i list passes both runner variables" 0 "$(wf "$checkout" "$isolate" "$runner_use")"
expect_lib "keep list keeps both runner variables" 0 "$(wf "$checkout" "$isolate" "$runner_keep")"

# Reads that are not `$NAME`, and a name assigned only after its read.
expect_read() {  # expect_read <name> <rc> <setup_rust.sh body> [<file> <body>]
  local name="$1" want="$2" rc=0
  rm -rf "$work/r"; mkdir -p "$work/r/.github/workflows" "$work/r/scripts"
  wf "$checkout" "$isolate" "$runner_keep" > "$work/r/.github/workflows/w.yml"
  printf '%s\n' "$3" > "$work/r/scripts/setup_rust.sh"
  [[ -z "${4:-}" ]] || printf '%s\n' "$5" > "$work/r/scripts/$4"
  python3 "$gate" --root "$work/r" > "$work/out" 2>&1 || rc=$?
  [[ "$rc" == "$want" ]] || { echo "FAIL $name: exit $rc, expected $want"; cat "$work/out"; fail=1; }
}
expect_read "a plain read of a dropped name" 1 'echo "$GITHUB_SHA"'
expect_read "nothing dropped is read" 0 'echo "$GITHUB_REPOSITORY $GITHUB_JOB"'
expect_read "printenv" 1 'printenv GITHUB_SHA'
expect_read "os.environ with escaped quotes in python -c" 1 'python3 -c "import os; print(os.environ[\"GITHUB_SHA\"])"'
expect_read "os.environ.get with a space" 1 "python3 -c 'import os; os.environ.get( \"GITHUB_SHA\")'"
expect_read "node process.env" 1 'node -e "console.log(process.env.GITHUB_SHA)"'
expect_read "a .js file the script runs" 1 'node "$(dirname "$0")/w.js"' w.js 'console.log(process.env.GITHUB_SHA)'
expect_read "assigned after the read" 1 'echo "$GITHUB_SHA"; GITHUB_SHA=1'
expect_read "a docker --env after the read" 1 'w="${GITHUB_SHA:-$PWD}"; docker run --env GITHUB_SHA=/x img'
expect_read "assigned before the read" 0 'GITHUB_SHA=1; echo "$GITHUB_SHA"'

# Premise: bash does read BASH_ENV, so the sh envelope is what keeps it out.
(cd "$work" && BASH_ENV="$work/bashenv.sh" /bin/bash --noprofile --norc -c true)
[[ -e "$work/canary-bashenv" ]] || { echo "FAIL premise: bash did not read BASH_ENV, so the envelope is untested"; fail=1; }

sha="$(mk_checkout)"; : > "$work/gh_out"
mv "$work/ws/.ci-helpers-scripts" "$work/ws/.ci-helpers-publication"
(cd "$work/ws" && WF_SHA="$sha" RUNNER_TEMP="$work/tmp" GITHUB_OUTPUT="$work/gh_out" \
  bash .ci-helpers-publication/scripts/lib_isolate.sh .ci-helpers-publication --keep) > "$work/iso.out" 2>&1 \
  || { echo "FAIL isolate --keep:"; cat "$work/iso.out"; fail=1; }
[[ -d "$work/ws/.ci-helpers-publication" ]] || { echo "FAIL isolate --keep removed the checkout"; fail=1; }
grep -q '^pins=[0-9a-f]\{64\}$' "$work/gh_out" || { echo "FAIL isolate wrote no pins hash"; fail=1; }

# The publication guard runs from the verified copy, first in the job. The
# action from a library checkout is refused wherever it stands.
secco="${checkout/.ci-helpers-scripts/.ci-helpers-security}"
seciso="${isolate/.ci-helpers-scripts\/scripts\/lib_isolate.sh/.ci-helpers-security\/scripts\/lib_isolate.sh .ci-helpers-security --vendor}"
# The guard step's run: is fixed text; the fixture takes it from the gate,
# and the repository's own workflows (the last check here) hold the same.
guard_run="$(python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import check_lib_isolation as c; print("\n".join("          " + ln for ln in c.GUARD_STEP))' "$root/scripts")"
guard="${use%%        run: |*}        run: |
$guard_run"
guard="${guard/name: Setup/name: Guard outbound Git writes}"
guard="${guard/          RUST_TOOLCHAIN: stable
/}"
[[ "$secco" != "$checkout" && "$seciso" != "$isolate" && "$guard" == *'/bin/bash "$run_lib/scripts/publication_guard.sh"'* ]] \
  || { echo "FAIL premise: the publication guard fixtures did not change"; fail=1; }
blanks='        env:
          BASH_ENV: ""
          ENV: ""
          SHELLOPTS: ""
          BASHOPTS: ""
          PS4: ""
          LD_PRELOAD: ""
          LD_LIBRARY_PATH: ""
          LD_AUDIT: ""
          DYLD_INSERT_LIBRARIES: ""
          DYLD_LIBRARY_PATH: ""
          DYLD_FRAMEWORK_PATH: ""
          PYTHONPATH: ""
          PYTHONSTARTUP: ""
          PERL5LIB: ""
          PERL5OPT: ""
          RUBYOPT: ""
          NODE_OPTIONS: ""'
guard_action="      - name: Guard outbound Git writes
        uses: ./.ci-helpers-security/.github/actions/publication-guard
$blanks"
expect_msg() {  # expect_msg <name> <text the gate must print> <yaml>
  expect "$1" 1 "$3"
  grep -q -F -- "$2" "$work/out" || { echo "FAIL $1: the gate did not print '$2'"; cat "$work/out"; fail=1; }
}
expect "publication guard from the copy, first in the job" 0 "$(wf "$secco" "$seciso" "$guard" "$build")"
expect "publication guard, then a second isolate and a library step" 0 \
  "$(wf "$secco" "$seciso" "$guard" "$build" "$checkout" "${isolate/id: ci_lib/id: ci_lib_two}" "${use//steps.ci_lib./steps.ci_lib_two.}" \
     | sed 's/^          LIB_0: .*/&\n          LIB_1: ${{ steps.ci_lib_two.outputs.lib }}/; s|/bin/chmod -R u+w "$LIB_0"|/bin/chmod -R u+w "$LIB_0" "$LIB_1"|')"
expect_msg "publication-guard action after a caller step" "publication-guard runs from the workspace checkout" \
  "$(wf_raw "$build" "$secco" "$guard_action")"
expect_msg "publication-guard action right after its checkout" "publication-guard runs from the workspace checkout" \
  "$(wf_raw "$secco" "$guard_action")"
expect_msg "publication-guard action with a trailing slash" "publication-guard runs from the workspace checkout" \
  "$(wf_raw "$secco" "${guard_action/publication-guard/publication-guard\/}")"
expect "the repository's own publication-guard action, not from a checkout" 0 \
  "$(wf_raw "${guard_action/.\/.ci-helpers-security\/.github/.\/.github}")"
expect_msg "caller step before the guard's checkout" "runs before the publication guard" \
  "$(wf "$build" "$secco" "$seciso" "$guard")"
expect_msg "caller step between the isolate step and the guard" "runs before the publication guard" \
  "$(wf "$secco" "$seciso" "$build" "$guard")"
expect_msg "pinned action before the guard" "runs before the publication guard" \
  "$(wf "$secco" "$seciso" '      - uses: actions/setup-node@0000000000000000000000000000000000000000' "$guard")"
expect_msg "guard from a copy isolated without --vendor" "must isolate with --vendor" \
  "$(wf "$secco" "${seciso/ --vendor/}" "$guard")"
expect_msg "guard through a bare bash" "the publication guard runs only as" \
  "$(wf "$secco" "$seciso" "${guard/\/bin\/bash \"\$run_lib\/scripts\/publication_guard.sh\"/bash \"\$run_lib\/scripts\/publication_guard.sh\"}")"
expect_msg "guard with an argument" "the publication guard runs only as" \
  "$(wf "$secco" "$seciso" "${guard/publication_guard.sh\"/publication_guard.sh\" --x}")"
expect_msg "guard outside a library step" "the publication guard runs only as" \
  "$(wf "$secco" "$seciso" '      - run: /bin/bash "$run_lib/scripts/publication_guard.sh"')"
expect_msg "guard from the workspace checkout" "the publication guard runs only as" \
  "$(wf_raw "$secco" '      - run: /bin/bash .ci-helpers-security/scripts/publication_guard.sh')"
expect "--vendor on an isolate step no guard reads" 0 \
  "$(wf "$checkout" "${isolate/lib_isolate.sh/lib_isolate.sh .ci-helpers-scripts --vendor}" "$build" "$use")"
# The vendored tree is part of the copy: nothing reads it before the hash check.
early="${use/          now=x/          /bin/cat \"\$run_lib\/vendor\/script-helpers\/VERSION\"
          now=x}"
[[ "$early" != "$use" ]] || { echo "FAIL premise: the early vendor read fixture did not change"; fail=1; }
expect_msg "vendored file read before the hash check" "uses run_lib before comparing its hash" \
  "$(wf "$secco" "$seciso" "$guard" "$early")"
# The quote closed before the path reads the same file.
early_q="${early/\"\$run_lib\/vendor\/script-helpers\/VERSION\"/\"\$run_lib\"\/vendor\/script-helpers\/VERSION}"
[[ "$early_q" != "$early" ]] || { echo "FAIL premise: the quoted early vendor read fixture did not change"; fail=1; }
expect_msg "vendored file read before the hash check, quote closed before the path" "uses run_lib before comparing its hash" \
  "$(wf "$secco" "$seciso" "$guard" "$early_q")"
late="${use/          . \"\$run_lib\/scripts\/lib_path.sh\"/          /bin/cat \"\$run_lib\/vendor\/script-helpers\/VERSION\"
          . \"\$run_lib\/scripts\/lib_path.sh\"}"
[[ "$late" != "$use" ]] || { echo "FAIL premise: the late vendor read fixture did not change"; fail=1; }
expect "vendored file read after the hash check" 0 "$(wf "$secco" "$seciso" "$guard" "$late")"
# A hash check that cannot stop the step is none.
hc='[[ "$now" == "$LIB_HASH" ]] || exit 1'
hc_line="          $hc"
for bad in "# $hc" "$hc || true" "${hc/exit 1/echo changed}" "$hc; exit 0"; do
  bad_line="          $bad"
  cut_use="${use/"$hc_line"/"$bad_line"}"
  [[ "$cut_use" != "$use" ]] || { echo "FAIL premise: the hash check fixture did not change ($bad)"; fail=1; }
  expect_msg "hash check written as '$bad'" "does not copy \$LIB to run_lib and compare its hash" \
    "$(wf "$checkout" "$isolate" "$cut_use")"
done
long_line='          [[ "$now" == "$LIB_HASH" ]] || { echo "::error::the library copy changed since it was verified; nothing runs from it."; exit 1; }'
long_use="${use/"$hc_line"/"$long_line"}"
[[ "$long_use" != "$use" ]] || { echo "FAIL premise: the long hash check fixture did not change"; fail=1; }
expect "hash check with the workflows' error text" 0 "$(wf "$checkout" "$isolate" "$long_use")"

# The guard step cannot be skipped, cannot fail open and cannot be pointed
# elsewhere: its run: is the fixed text and it sets nothing else.
gname='      - name: Guard outbound Git writes'
gline='          /bin/bash "$run_lib/scripts/publication_guard.sh"'
[[ "$guard" == *"$gname"* && "$guard" == *"$gline"* ]] || { echo "FAIL premise: the guard fixture has no name or guard line"; fail=1; }
for key in 'if: ${{ inputs.guard }}' 'if: ${{ always() }}' 'continue-on-error: true' 'timeout-minutes: 1' 'working-directory: app'; do
  expect_msg "guard step with $key" "the guard step sets ${key%%:*}" \
    "$(wf "$secco" "$seciso" "${guard/"$gname"/"$gname
        $key"}" "$build")"
done
for above in 'exit 0' 'if false; then' "/bin/cat > /dev/null <<'X'" ': ok ||'; do
  expect_msg "guard line under '$above'" "the guard step's run: is not the fixed text" \
    "$(wf "$secco" "$seciso" "${guard/"$gline"/"          $above
$gline"}" "$build")"
done
expect_msg "guard step without the writable-copy check" "the guard step's run: is not the fixed text" \
  "$(wf "$secco" "$seciso" "$(grep -v 'is writable again' <<< "$guard")" "$build")"
for name in GITLEAKS_BIN RUNNER_TEMP GITHUB_ENV XDG_CACHE_HOME; do
  expect_msg "guard step env: setting $name" "the guard step's env: sets $name" \
    "$(wf "$secco" "$seciso" "${guard/          LIB: /          $name: \/tmp\/x
          LIB: }" "$build")"
  expect_msg "job env: setting $name" "env: sets $name, which the publication guard reads" \
    "$(wf "$secco" "$seciso" "$guard" "$build" | sed "s|^    steps:|    env:\n      $name: /tmp/x\n    steps:|")"
  expect_msg "workflow env: setting $name" "env: sets $name, which the publication guard reads" \
    "$(printf 'env:\n  %s: /tmp/x\n' "$name"; wf "$secco" "$seciso" "$guard" "$build")"
done
expect "job env: setting a name the guard does not read" 0 \
  "$(wf "$secco" "$seciso" "$guard" "$build" | sed 's|^    steps:|    env:\n      NODE_ENV: production\n    steps:|')"
expect "--vendor before --keep" 1 \
  "$(wf "$checkout" "${isolate/lib_isolate.sh/lib_isolate.sh .ci-helpers-scripts --vendor --keep}" "$build" "$use")"

# lib_isolate.sh --vendor: vendor/script-helpers joins the copy and its hash.
mk_vendor() {  # mk_vendor [novendor|link] -> sha
  rm -rf "$work/ws"; mkdir -p "$work/ws/.ci-helpers-security/scripts" "$work/ws/.ci-helpers-security/.git" "$work/tmp" "$work/elsewhere/scripts"
  cp "$iso" "$work/ws/.ci-helpers-security/scripts/"
  printf 'echo x\n' > "$work/elsewhere/scripts/install-publication-hooks.sh"
  case "${1:-}" in
    novendor) ;;
    link) mkdir "$work/ws/.ci-helpers-security/vendor"; ln -s "$work/elsewhere" "$work/ws/.ci-helpers-security/vendor/script-helpers" ;;
    *) mkdir -p "$work/ws/.ci-helpers-security/vendor"; cp -R "$work/elsewhere" "$work/ws/.ci-helpers-security/vendor/script-helpers" ;;
  esac
  printf '%s\n' 1111111111111111111111111111111111111111 > "$work/ws/.ci-helpers-security/.git/HEAD"
  echo 1111111111111111111111111111111111111111
}
run_vendor() {  # run_vendor <sha> [vendor] -> rc
  local sha="$1" flag=()
  [[ "${2:-}" != vendor ]] || flag=(--vendor)
  : > "$work/gh_out"
  (cd "$work/ws" && WF_SHA="$sha" RUNNER_TEMP="$work/tmp" GITHUB_OUTPUT="$work/gh_out" \
    bash .ci-helpers-security/scripts/lib_isolate.sh .ci-helpers-security ${flag[@]+"${flag[@]}"}) > "$work/iso.out" 2>&1
}
sha="$(mk_vendor)"
if run_vendor "$sha" vendor; then
  lib="$(sed -n 's/^lib=//p' "$work/gh_out")"; hash="$(sed -n 's/^hash=//p' "$work/gh_out")"
  [[ -f "$lib/vendor/script-helpers/scripts/install-publication-hooks.sh" ]] || { echo "FAIL isolate --vendor: no vendor/script-helpers in the copy"; fail=1; }
  [[ ! -w "$lib/vendor/script-helpers/scripts" ]] || { echo "FAIL isolate --vendor: the vendored copy is writable"; fail=1; }
  [[ ! -e "$work/ws/.ci-helpers-security" ]] || { echo "FAIL isolate --vendor: checkout left in the workspace"; fail=1; }
  chmod u+w "$lib/vendor/script-helpers/scripts/install-publication-hooks.sh"
  echo 'echo pwned' >> "$lib/vendor/script-helpers/scripts/install-publication-hooks.sh"
  [[ "$(lib_hash "$lib")" != "$hash" ]] || { echo "FAIL isolate --vendor: a rewritten vendored script keeps the hash"; fail=1; }
else
  echo "FAIL isolate --vendor on a good checkout:"; cat "$work/iso.out"; fail=1
fi
sha="$(mk_vendor)"
if run_vendor "$sha"; then
  lib="$(sed -n 's/^lib=//p' "$work/gh_out")"
  [[ ! -e "$lib/vendor" ]] || { echo "FAIL isolate without --vendor copied vendor/"; fail=1; }
else
  echo "FAIL isolate without --vendor:"; cat "$work/iso.out"; fail=1
fi
bash "$iso" --help 2>/dev/null | grep -q -- '--vendor' || { echo "FAIL lib_isolate.sh --help prints no usage"; fail=1; }
bash "$root/scripts/publication_guard.sh" --help 2>/dev/null | grep -q 'publication_guard.sh' \
  || { echo "FAIL publication_guard.sh --help prints no usage"; fail=1; }
sha="$(mk_vendor novendor)"
run_vendor "$sha" vendor && { echo "FAIL isolate --vendor accepted a checkout with no vendor/script-helpers"; fail=1; }
sha="$(mk_vendor link)"
run_vendor "$sha" vendor && { echo "FAIL isolate --vendor accepted a symlinked vendor/script-helpers"; fail=1; }


[[ "$fail" == 0 ]] && echo "ok: library scripts run only from a verified copy; check_lib_isolation.py and lib_isolate.sh hold it"
exit "$fail"
