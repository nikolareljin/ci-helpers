#!/usr/bin/env python3
"""Reject workflow settings that publish scanner diagnostics."""

from pathlib import Path
import re
import subprocess
import sys

import yaml

RELEASE_SCRIPT = re.compile(r"scripts/github_release\.sh")
GUARD_RUN = '/bin/bash "$run_lib/scripts/publication_guard.sh"'
# Every `write` permission makes a job a writer, a scope GitHub adds later
# included. This is the only exception: a write that puts nothing in the
# repository, an issue, a pull request, a package or anything shown on one.
NOT_PUBLISHING = {
    "id-token": "mints an OIDC token for another service; it grants no write on GitHub",
}
# A token that is not the job's own writes whatever `permissions` says: a
# PAT, an app token, a deploy key, a token from an input or another step's
# output. secrets.GITHUB_TOKEN and github.token are the job's token, which
# `permissions` already bounds, so they are not counted here.
TOKEN_ENV = {"GH_TOKEN", "GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN"}
TOKEN_WITH = {
    "token", "github-token", "github_token", "gh-token", "gh_token", "repo-token", "repo_token",
    "access-token", "access_token", "personal-access-token", "personal_access_token", "pat",
    "ssh-key", "ssh_key", "deploy-key", "deploy_key",
}
# The job's token alone, or one spelling of it falling back to the other.
JOB_TOKEN = re.compile(
    r"\$\{\{\s*(?:github\.token|secrets\.GITHUB_TOKEN)(?:\s*\|\|\s*(?:github\.token|secrets\.GITHUB_TOKEN))*\s*\}\}",
    re.I,
)
# Any use of the secrets context but exactly secrets.GITHUB_TOKEN:
# secrets.X, secrets['X'], toJSON(secrets).
OWN_SECRET = re.compile(r"\bsecrets\b(?!\.GITHUB_TOKEN\b)", re.I)
# The same inside an expression written into a run: text.
RUN_SECRET = re.compile(r"\$\{\{(?:(?!\}\}).)*?\bsecrets\b(?!\.GITHUB_TOKEN\b)", re.I | re.S)
APP_TOKEN = re.compile(r"(?:^|/)create-github-app-token(?:@|$)")
# A command that publishes to GitHub with whatever token it is handed.
# Options may stand between the two words: `gh pr -R owner/repo create`.
PUBLISH_CLI = re.compile(
    r"(?<![\w.-])gh(?:\.exe)?\s+(?:pr|issue|release|gist)(?:\s+--?[\w-]+(?:=\S+|[ \t]+[^\s-]\S*)?)*?"
    r"\s+(?:create|edit|comment|upload|review|merge)\b"
    r"|\bwingetcreate(?:\.exe)?\s+submit\b",
    re.I,
)
# One `gh api` command, to the end of the line or the next pipe or list
# operator outside quotes. It writes with a method that is not the literal
# GET (a variable is not), with no method and a field or a body (gh then
# sends POST), and with arguments from an array or `$@`, which can hold either.
GH_API = re.compile(r"(?<![\w.-])gh(?:\.exe)?\s+api\b((?:\"[^\"]*\"|'[^']*'|[^\n|;&\"'])*)", re.I)
GH_API_METHOD = re.compile(r"\s(?:-X\s*=?\s*|--method(?:=|\s+))([^\s]*)")
GH_API_FIELD = re.compile(r"\s(?:-[fF]|--field|--raw-field|--input)")
GH_API_SPLAT = re.compile(r"\[[@*]\]|\$[@*]")
GH_API_PWSH_SPLAT = re.compile(r"\s@\w")
QUOTED = re.compile(r"\"[^\"]*\"|'[^']*'")
WINGET = re.compile(r"\bwingetcreate(?:\.exe)?\b", re.I)
# How a secret under another name reaches GitHub: a token variable gh and
# git read, named in the run: text (`GH_TOKEN="$PAT" gh ...`), `gh auth`,
# or the API hosts.
GITHUB_CLIENT = re.compile(
    r"\b(?:GH|GITHUB)(?:_ENTERPRISE)?_TOKEN\b"
    r"|(?<![\w.-])gh(?:\.exe)?\s+auth\b"
    r"|\b(?:api|uploads)\.github\.com\b|\bGITHUB_(?:API|GRAPHQL)_URL\b",
    re.I,
)


def is_guard(step):
    """The outbound guard: the library step that runs it from the verified
    copy, or the publication-guard action. A step that can be skipped, or
    whose failure the job ignores, is no guard."""
    if "if" in step or "continue-on-error" in step:
        return False
    if "publication-guard" in str(step.get("uses", "")):
        return True
    return any(line.strip() == GUARD_RUN for line in str(step.get("run", "")).splitlines())


def write_grants(job, doc):
    """The write permissions that make a job a writer, empty for none. They
    are the job's `permissions`, else the workflow's: a job's own block
    replaces the workflow's whole. `write-all` counts. So does a job with no
    block at either level, whose token is the repository default and may be
    read and write, and a value that is neither a mapping nor `read-all`."""
    if "permissions" in job:
        permissions = job["permissions"]
    elif "permissions" in doc:
        permissions = doc["permissions"]
    else:
        return ["default"]
    if permissions == "read-all":
        return []
    if not isinstance(permissions, dict):
        return [str(permissions)]
    return sorted(str(scope) for scope, level in permissions.items()
                  if level not in ("read", "none") and scope not in NOT_PUBLISHING)


def foreign_token(value):
    """A token value that is not exactly the job's own token, or empty."""
    value = str("" if value is None else value).strip()
    return bool(value) and not JOB_TOKEN.fullmatch(value)


def gh_api_writes(arguments):
    method = GH_API_METHOD.search(arguments)
    if method:
        return method.group(1).strip("\"'").upper() != "GET"
    return bool(GH_API_FIELD.search(arguments) or GH_API_SPLAT.search(arguments)
                or GH_API_PWSH_SPLAT.search(QUOTED.sub(" q", arguments)))


def token_writer(job, doc):
    """Why a job writes with a token `permissions` does not bound, or runs a
    command that publishes to GitHub; empty for neither."""
    why = []
    steps = [s for s in job.get("steps") or [] if isinstance(s, dict)]
    envs = [doc.get("env"), job.get("env")] + [s.get("env") for s in steps]
    # A secret in an env: of the job, or written into a run: text.
    secret_env = any(RUN_SECRET.search(str(s.get("run", ""))) for s in steps)
    for env in envs:
        for name, value in (env or {}).items() if isinstance(env, dict) else ():
            if OWN_SECRET.search(str(value)):
                secret_env = True
            if str(name).upper() in TOKEN_ENV and foreign_token(value):
                why.append("%s is not the job's token" % name)
    for step in steps:
        options = step.get("with")
        for name, value in (options or {}).items() if isinstance(options, dict) else ():
            if str(name).lower() in TOKEN_WITH and foreign_token(value):
                why.append("with.%s is not the job's token" % name)
        if APP_TOKEN.search(str(step.get("uses", "")).lower()):
            why.append("create-github-app-token")
        # Matched as written and with comment-only lines dropped, and a
        # match in either counts: a line that starts with `#` still runs in
        # a heredoc, a quoted string or after a PowerShell `<# #>` block,
        # and a comment line inside a continued command hides it otherwise.
        # A backslash or backtick line continuation is one command.
        text = str(step.get("run", ""))
        for run in (text, re.sub(r"(?m)^[ \t]*#.*$", "", text)):
            run = re.sub(r"[\\`][ \t]*\n\s*", " ", run)
            if PUBLISH_CLI.search(run) or any(gh_api_writes(m.group(1)) for m in GH_API.finditer(run)):
                why.append("a publishing command")
            elif WINGET.search(run) and re.search(r"--submit\b", run):
                why.append("wingetcreate --submit")
            elif secret_env and re.search(r"(?<![\w-])--token\b", run):
                why.append("--token with a secret in env")
            elif secret_env and GITHUB_CLIENT.search(run):
                why.append("a token variable, gh auth or the API with a secret in env")
    return why


def mandatory_outcome(condition, key):
    match = re.fullmatch(
        r"\$\{\{\s*(.+?)\s+&&\s+steps\." + re.escape(key)
        + r"\.outcome\s*==\s*'success'\s*\}\}", condition,
    )
    if not match:
        return False
    prefix = match.group(1).strip()
    if prefix == "always()":
        return True
    if not prefix.startswith("(") or not prefix.endswith(")"):
        return False
    depth, quote = 0, ""
    for index, char in enumerate(prefix):
        if quote:
            if char == quote:
                quote = ""
            continue
        if char in "\"'":
            quote = char
        elif char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
        if depth == 0 and index != len(prefix) - 1:
            return False
    return depth == 0 and not quote


def violations(doc):
    problems = []
    trigger = doc.get("on", doc.get(True, {}))
    declared = trigger.get("workflow_call", {}).get("inputs", {}) if isinstance(trigger, dict) else {}
    for job in (doc.get("jobs") or {}).values():
        if not isinstance(job, dict):
            continue
        steps = job.get("steps", [])
        checked = {}
        for step in steps:
            uses = str(step.get("uses", ""))
            options = step.get("with") or {}
            if uses.endswith("/.github/actions/publication-check"):
                checked[step.get("id")] = options
            # A release step is scripts/github_release.sh with its inputs in
            # env (the release action it replaced took them in `with`; a step
            # that still uses the action is checked the same way).
            script = RELEASE_SCRIPT.search(str(step.get("run", ""))) is not None
            if script or re.search(r"(?:actions/upload-artifact|softprops/action-gh-release)@", uses):
                release = script or "action-gh-release" in uses
                if script:
                    options = step.get("env") or {}
                    files_key, body_key, notes_keys = "FILES", "BODY_PATH", ("BODY", "GENERATE_RELEASE_NOTES")
                else:
                    files_key, body_key, notes_keys = ("files" if release else "path"), "body_path", ("body", "generate_release_notes")
                condition = str(step.get("if", ""))
                matches = re.findall(r"steps\.([A-Za-z_][\w-]*)\.outcome\s*==\s*'success'", condition)
                guards = [key for key in matches if key in checked]
                if len(guards) != 1 or not mandatory_outcome(condition, guards[0]):
                    problems.append("file upload lacks mandatory payload check")
                    continue
                key = guards[0]
                if checked[key].get("mode") != ("release" if release else "artifact"):
                    problems.append("file upload uses wrong payload check")
                if (not release or files_key in options) and options.get(files_key) != "${{ steps." + key + ".outputs.paths }}":
                    problems.append("file upload bypasses checked snapshot")
                if body_key in options and options[body_key] != "${{ steps." + key + ".outputs.body_path }}":
                    problems.append("release notes bypass checked snapshot")
                if any(options.get(k) for k in notes_keys):
                    problems.append("release generates unchecked notes")
        scanner_job = bool(re.search(r"gitleaks|foxguard", str(job.get("uses", "")), re.I))
        for step in steps + [job]:
            uses = str(step.get("uses", ""))
            options = step.get("with") or {}
            if re.search(r"gitleaks|foxguard", uses, re.I):
                scanner_job = True
                for key in ("upload_artifact", "upload_sarif", "upload-sarif"):
                    value = options.get(key, False)
                    forwarded = (
                        key == "upload_artifact"
                        and value == "${{ inputs.upload_artifact }}"
                        and uses == "./.ci-helpers-actions/.github/actions/gitleaks-scan"
                        and declared.get(key, {}).get("default") is False
                    )
                    if str(value).lower() not in ("false", "") and not forwarded:
                        problems.append("scanner upload enabled")
                if str(options.get("fail_on_findings", True)).lower() == "false":
                    problems.append("scanner enforcement disabled")
        if scanner_job:
            for step in steps:
                if re.search(r"upload-artifact|upload-sarif", str(step.get("uses", ""))):
                    problems.append("scanner job publishes diagnostics")
        writer = bool(write_grants(job, doc)) or bool(token_writer(job, doc))
        writer = writer or bool(re.search(r"git (?:[^\n]* )?push|create_production\.sh|publish_homebrew\.sh", yaml.safe_dump(job)))
        if writer and steps and not any(is_guard(s) for s in steps):
            problems.append("outbound writer lacks guard")
        if writer and steps:
            for step in steps:
                if is_guard(step):
                    break
                if re.search(r"git (?:[^\n]* )?push|gh (?:pr|issue|release|gist) (?:create|edit|comment|upload)|action-gh-release|upload-release-asset|github_release\.sh", yaml.safe_dump(step)):
                    problems.append("writer publishes before its guard")
    return problems


def main():
    root = Path(__file__).resolve().parents[1]
    try:
        for path in (root / ".github/workflows").glob("*.yml"):
            if violations(yaml.safe_load(path.read_text())):
                subprocess.run(["bash", str(root / "vendor/script-helpers/scripts/security_notice.sh"), "Security"], check=False)
                return 1
    except (OSError, ValueError, yaml.YAMLError):
        subprocess.run(["bash", str(root / "vendor/script-helpers/scripts/security_notice.sh"), "Security"], check=False)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
