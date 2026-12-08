#!/usr/bin/env python3
"""Refuse a Vercel prebuilt payload that makes the CLI read outside it.

    /usr/bin/python3 -I vercel_output_check.py check PAYLOAD_DIR TARGET
    /usr/bin/python3 -I vercel_output_check.py refs SOURCE_DIR TREE

The payload comes from a job that ran the caller's code, and
`vercel deploy --prebuilt` reads it on the runner with the token in its
environment. Measured with the pinned CLI (68.6.0) against a local stand-in
for the API:

  - a `filePathMap` value in a function's `.vc-config.json`, and
    `bulkRedirectsPath` in the local config, are uploaded with their
    content when they resolve through a directory symlink that leaves the
    deploy directory (`link -> /proc/self`, `link/environ`);
  - a `vercel.ts` (or .js, .mjs, ...) config in the deploy directory is
    bundled and run with Node, after `.env` is loaded;
  - a `.git` directory there is read with `git`, which runs what its
    config names (`core.fsmonitor`).

scripts/vercel_deploy.sh closes the last two by how it starts the CLI
(`--local-config`, an empty PATH). This check closes the first and the
rest of what the CLI reads beside `.vercel/output`. The rule that carries
it: no symlink in the payload is absolute or holds `..`, so every link
points at or below its own directory, and a relative path with no `..`
cannot leave the payload through one.

check  PAYLOAD_DIR is the deploy directory, TARGET `production` or
       `preview`. Refused:
         - no `.vercel/output/config.json` with `"version": 3` (the Build
           Output API), or a `.vercel` or `.vercel/output` that is a link;
         - anything in `.vercel` but `output`, `routes.json` and
           `vercel.json`: a `project.json` or `repo.json` there would name
           the project the token deploys to;
         - a `.git`, `.now` or `now.json` at the root;
         - a symlink, anywhere, that is absolute or holds `..`;
         - a `.vc-config.json` in the build output that is a symlink, a
           directory or spelled in another case, that is not a JSON
           object, or whose `filePathMap` holds a value that is not a
           relative path with no `..`, or that is not a file in the
           payload;
         - a `builds.json` that records a failed build or another target;
         - a local config that is not a JSON object, whose `env` or
           `build.env` is not an object of strings (the CLI fills a name
           without a value from its own environment), or whose
           `bulkRedirectsPath` is not a relative path with no `..`, or
           that holds `scope`, `projectId` or `orgId` (the CLI sends them
           to the API beside the project it was given);
         - a `vercel.ts`, `vercel.toml` or the like with no JSON beside
           it: the CLI would have to run or compile it in this job.
       Prints `local_config=<path relative to PAYLOAD_DIR>`, empty when the
       payload has none: `vercel.json`, else `.vercel/vercel.json` (what
       `vercel build` compiles a `vercel.ts` or `vercel.toml` to).
refs   Prints, NUL-separated, every `filePathMap` value under
       SOURCE_DIR/.vercel/output that is a plain relative path, a file in
       SOURCE_DIR and not yet in TREE. The build job packs these files
       even when `payload_excludes` matches them.

Exit 0 when the payload passes, 1 on a refusal, 2 on usage. Python 3.8 or
later, standard library only.
"""
import json
import os
import stat
import sys

MAX_JSON = 16 * 1024 * 1024
VERCEL_DIR_ALLOWED = ("output", "routes.json", "vercel.json")
# What the CLI compiles or runs to get a config (VERCEL_CONFIG_EXTENSIONS
# in 68.6.0, and vercel.toml).
CONFIG_SOURCES = tuple("vercel." + ext for ext in ("ts", "mts", "cts", "js", "mjs", "cjs", "toml"))
TARGETS = ("production", "preview")
PROJECT_KEYS = ("scope", "projectId", "orgId")


class Refused(Exception):
    pass


def shown(text):
    """A value for a message: printable ASCII, capped."""
    text = "".join(c if 32 <= ord(c) < 127 else "?" for c in str(text))
    return text if len(text) <= 200 else text[:200] + "..."


def is_plain_file(path):
    try:
        return stat.S_ISREG(os.lstat(path).st_mode)
    except OSError:
        return False


def is_plain_dir(path):
    try:
        return stat.S_ISDIR(os.lstat(path).st_mode)
    except OSError:
        return False


def load_json(path, label):
    try:
        if os.path.getsize(path) > MAX_JSON:
            raise Refused(f"{label} is over 16 MiB")
        with open(path, "rb") as handle:
            return json.loads(handle.read().decode("utf-8"))
    except (OSError, ValueError) as exc:
        raise Refused(f"{label} is not valid JSON ({shown(exc)})")


def rel_path(value, label):
    """VALUE as a relative path with no `..`: its segments."""
    if not isinstance(value, str):
        raise Refused(f"{label} is not a string")
    if not value:
        raise Refused(f"{label} is empty")
    if any(ord(c) < 32 or ord(c) == 127 for c in value) or "\\" in value:
        raise Refused(f"{label} holds a control character or a backslash")
    if value.startswith("/") or value.startswith("~"):
        raise Refused(f"{label} is an absolute path ('{shown(value)}')")
    parts = [p for p in value.split("/") if p not in ("", ".")]
    if ".." in parts:
        raise Refused(f"{label} holds a '..' segment ('{shown(value)}')")
    if not parts:
        raise Refused(f"{label} names no file ('{shown(value)}')")
    return parts


def file_path_map(config, label):
    """The filePathMap values of one .vc-config.json, checked for type."""
    if not isinstance(config, dict):
        raise Refused(f"{label} is not a JSON object")
    mapping = config.get("filePathMap")
    if mapping is None:
        return []
    if not isinstance(mapping, dict):
        raise Refused(f"{label}: filePathMap is not an object")
    return list(mapping.values())


def walk(root):
    """Every entry under ROOT, links not followed: (path, lstat)."""
    def unreadable(exc):
        raise Refused(f"cannot read '{shown(os.path.relpath(exc.filename or root, root))}' ({shown(exc)})")

    for current, dirs, files in os.walk(root, onerror=unreadable, followlinks=False):
        for name in sorted(dirs + files):
            path = os.path.join(current, name)
            yield path, os.lstat(path)


def check_tree(root):
    """Symlinks and entry types in the payload, and every .vc-config.json
    in the build output. A link there points at or below its own
    directory, so the CLI's walk of the output reaches no other."""
    output = os.path.join(root, ".vercel", "output")
    for path, info in walk(root):
        rel = os.path.relpath(path, root)
        mode = info.st_mode
        # The CLI takes every entry of that name in the output for a
        # function's config and reads it through a link. Only a regular
        # file is read here, so nothing else may carry the name, in any
        # spelling a case-insensitive file system would open as it.
        if path.startswith(output + os.sep) and os.path.basename(path).casefold() == ".vc-config.json" \
                and (not stat.S_ISREG(mode) or os.path.basename(path) != ".vc-config.json"):
            raise Refused(f"'{shown(rel)}' is not a regular file named .vc-config.json; "
                          "a function's config is read as a file, not through a link or under another spelling")
        if stat.S_ISLNK(mode):
            target = os.readlink(path)
            if target.startswith("/") or ".." in target.split("/"):
                raise Refused(f"the symlink '{shown(rel)}' is absolute or holds '..'; "
                              "only a relative link that points down is deployed")
            continue
        if not (stat.S_ISREG(mode) or stat.S_ISDIR(mode)):
            raise Refused(f"'{shown(rel)}' is not a file, a directory or a symlink")
        if not stat.S_ISREG(mode) or os.path.basename(path) != ".vc-config.json":
            continue
        if not path.startswith(output + os.sep):
            continue
        label = shown(rel)
        for value in file_path_map(load_json(path, label), label):
            parts = rel_path(value, f"{label}: a filePathMap value")
            target = os.path.join(root, *parts)
            if not os.path.lexists(target):
                raise Refused(f"{label}: filePathMap names '{shown(value)}', which is not in the payload. "
                              "It was not there when the build job packed, or is under a directory "
                              "the build ran above (run the build in working_directory)")
            if not os.path.isfile(target):
                raise Refused(f"{label}: the filePathMap value '{shown(value)}' is not a file")


def check_layout(root):
    vercel = os.path.join(root, ".vercel")
    output = os.path.join(vercel, "output")
    if not is_plain_dir(vercel) or not is_plain_dir(output):
        raise Refused("there is no .vercel/output directory in the payload. The build makes it: "
                      "`vercel build` (vercel_build), or a build_command that writes the Build Output API")
    config = os.path.join(output, "config.json")
    if not is_plain_file(config):
        raise Refused(".vercel/output has no config.json: it is not a Build Output API directory")
    data = load_json(config, ".vercel/output/config.json")
    if not isinstance(data, dict) or data.get("version") != 3:
        raise Refused(".vercel/output/config.json does not say \"version\": 3 (the Build Output API)")
    for name in sorted(os.listdir(vercel)):
        if name not in VERCEL_DIR_ALLOWED:
            raise Refused(f".vercel/{shown(name)} is in the payload; only output, routes.json and vercel.json "
                          "may be. The project is named by project_id and org_id, not by a file")
        if name != "output" and not is_plain_file(os.path.join(vercel, name)):
            raise Refused(f".vercel/{name} is not a regular file")
    for name in (".git", ".now", "now.json"):
        if os.path.lexists(os.path.join(root, name)):
            raise Refused(f"{name} is at the root of the payload; the Vercel CLI reads it. "
                          "Leave it out with payload_excludes")


def check_builds(root, target):
    builds = os.path.join(root, ".vercel", "output", "builds.json")
    if not os.path.lexists(builds):
        return
    if not is_plain_file(builds):
        raise Refused(".vercel/output/builds.json is not a regular file")
    data = load_json(builds, ".vercel/output/builds.json")
    if not isinstance(data, dict):
        raise Refused(".vercel/output/builds.json is not a JSON object")
    listed = data.get("builds")
    failed = "error" in data or (isinstance(listed, list)
                                 and any(isinstance(b, dict) and "error" in b for b in listed))
    if failed:
        raise Refused(".vercel/output/builds.json records a failed build; nothing is deployed from it")
    built = data.get("target")
    if isinstance(built, str) and built != target:
        raise Refused(f".vercel/output was built for the target '{shown(built)}', and this deploy is "
                      f"'{target}'. Build with the same `production` input")


def check_local_config(root):
    """The config the CLI is given with --local-config, relative to ROOT."""
    sources = [n for n in CONFIG_SOURCES if os.path.lexists(os.path.join(root, n))]
    plain = os.path.join(root, "vercel.json")
    compiled = os.path.join(root, ".vercel", "vercel.json")
    if os.path.lexists(plain):
        if sources:
            raise Refused(f"vercel.json and {sources[0]} are both in the payload; the Vercel CLI takes one config")
        chosen, label = plain, "vercel.json"
    elif os.path.lexists(compiled):
        chosen, label = compiled, ".vercel/vercel.json"
    elif sources:
        raise Refused(f"{sources[0]} is in the payload with no .vercel/vercel.json beside it. The deploy job "
                      "does not compile or run a config: build with vercel_build, which writes that file, "
                      "or commit a vercel.json")
    else:
        return ""
    if not is_plain_file(chosen):
        raise Refused(f"{label} is not a regular file")
    data = load_json(chosen, label)
    if not isinstance(data, dict):
        raise Refused(f"{label} is not a JSON object")
    build = data.get("build")
    if build is not None and not isinstance(build, dict):
        raise Refused(f"{label}: build is not an object")
    for name, env in (("env", data.get("env")), ("build.env", (build or {}).get("env"))):
        if env is None:
            continue
        if not isinstance(env, dict) or not all(isinstance(v, str) for v in env.values()):
            raise Refused(f"{label}: {name} is not an object of strings. A name without a value "
                          "would be filled from the environment of the deploy step")
    # The CLI sends these to the API beside the project it was given:
    # scope as a team lookup with the token, projectId and orgId in the
    # deployment body. project_id and org_id name the project.
    for key in PROJECT_KEYS:
        if key in data:
            raise Refused(f"{label}: {key} names a project or team; project_id and org_id do. Remove it")
    redirects = data.get("bulkRedirectsPath")
    if redirects is not None:
        rel_path(redirects, f"{label}: bulkRedirectsPath")
    return label


def check(directory, target):
    if target not in TARGETS:
        print("vercel_output_check: TARGET is production or preview", file=sys.stderr)
        return 2
    if not is_plain_dir(directory):
        raise Refused("the payload is not a directory")
    root = os.path.realpath(directory)
    check_layout(root)
    check_tree(root)
    check_builds(root, target)
    local = check_local_config(root)
    print(f"local_config={local}")
    return 0


def refs(directory, tree):
    output = os.path.join(directory, ".vercel", "output")
    found = set()
    if is_plain_dir(output):
        for path, info in walk(output):
            if not stat.S_ISREG(info.st_mode) or os.path.basename(path) != ".vc-config.json":
                continue
            try:
                values = file_path_map(load_json(path, "a .vc-config.json"), "a .vc-config.json")
            except Refused:
                continue  # check refuses it, with its name
            for value in values:
                try:
                    found.add("/".join(rel_path(value, "a filePathMap value")))
                except Refused:
                    continue
    missing = [name for name in sorted(found)
               if os.path.isfile(os.path.join(directory, name)) and not os.path.exists(os.path.join(tree, name))]
    sys.stdout.write("".join(name + "\0" for name in missing))
    return 0


def main(argv):
    try:
        if len(argv) == 4 and argv[1] == "check":
            return check(argv[2], argv[3])
        if len(argv) == 4 and argv[1] == "refs":
            return refs(argv[2], argv[3])
    except Refused as exc:
        print(f"::error::vercel_output_check: {exc}", file=sys.stderr)
        return 1
    print("usage: vercel_output_check.py check PAYLOAD_DIR production|preview | refs SOURCE_DIR TREE", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
