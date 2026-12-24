"""Validate gh publication payloads before the real CLI sends them."""

import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from urllib.parse import unquote

TOOL_NAME = "Security"
BASH = shutil.which("bash") or "bash"

# A command runs only when it is listed here; an alias, an extension or a
# subcommand this file does not know is refused.
#
# Another name gh has for a group. Only names as old as the group: a gh that
# lacks a newer one (`at`, `agent`) runs an alias or an extension of that name.
FAMILY_ALIASES = {"cs": "codespace", "ext": "extension", "extensions": "extension", "rs": "ruleset"}
# Unchecked: none of these sends the caller's text to GitHub, and `secret`
# and the `auth` token are values that are meant to be secret.
UNCHECKED_FAMILIES = {"completion", "help", "version"}
# gh runs an alias the user set inside a group (`gh auth <alias>`), so a group
# is unchecked for the subcommands listed here only.
UNCHECKED_VERBS = {
    "auth": {"git-credential", "login", "logout", "refresh", "setup-git", "status", "switch", "token"},
    "config": {"clear-cache", "get", "list", "ls", "set"},
    "secret": {"delete", "list", "ls", "remove", "set"},
}
# What `gh help` may name: a help topic, or a group every gh has. `gh help
# <extension> <arguments>` runs the extension with those arguments, and a gh
# without a newer group (`attestation`, `discussion`) may have one of that name.
HELP_TOPICS = {"accessibility", "actions", "environment", "exit-codes", "formatting", "mintty", "reference", "telemetry"}
HELP_GROUPS = {
    "alias", "api", "auth", "browse", "codespace", "completion", "config", "extension", "gist", "gpg-key", "help",
    "issue", "label", "pr", "release", "repo", "run", "search", "secret", "ssh-key", "status", "version", "workflow",
}
# Read-only (and `codespace` stop, delete, rebuild, which take a name only):
# what they send (a search query, a name) is checked, and their output is
# GitHub's, shown as it comes.
READ_FAMILIES = {"browse", "status"}
READ_VERBS = {
    "agent-task": {"list", "view"},
    "alias": {"list", "ls"},
    "attestation": {"download", "inspect", "trusted-root", "verify"},
    "cache": {"list", "ls"},
    "codespace": {"list", "ls", "view", "logs", "stop", "delete", "rebuild"},
    "discussion": {"list", "ls", "view"},
    "extension": {"list", "ls"},
    "gist": {"list", "ls", "view", "clone"},
    "gpg-key": {"list", "ls"},
    "issue": {"list", "ls", "view", "status"},
    "label": {"list", "ls"},
    "org": {"list", "ls"},
    "pr": {"list", "ls", "view", "status", "diff", "checks", "checkout", "co"},
    "project": {"list", "ls", "view", "field-list", "item-list"},
    "release": {"list", "ls", "view", "download", "verify", "verify-asset"},
    "repo": {"list", "ls", "view", "clone", "sync", "set-default", "read-dir", "read-file", "gitignore", "license"},
    "ruleset": {"list", "ls", "view"},
    "run": {"list", "ls", "view", "watch", "download"},
    "search": {"code", "commits", "issues", "prs", "repos"},
    "ssh-key": {"list", "ls"},
    "variable": {"list", "ls", "get"},
    "workflow": {"list", "ls", "view"},
}
# Sending: arguments, named files and file operands are checked, and the
# output is captured and checked. `api` is one too, whatever follows it.
# Not here, so refused: `gist edit`, `alias set` and `alias import` (an alias
# would hide the command it runs), `extension exec`, and every `codespace`
# subcommand that takes files, a stream or free text.
SEND_VERBS = {
    "agent-task": {"create"},
    "alias": {"delete"},
    "cache": {"delete"},
    "discussion": {"create", "comment", "edit"},
    "extension": {"create", "install", "remove", "uninstall", "upgrade"},
    "gist": {"create", "new", "delete", "rename"},
    "gpg-key": {"add", "delete"},
    "issue": {
        "create", "new", "artifact", "close", "comment", "delete", "develop", "edit", "lock", "pin",
        "reopen", "transfer", "unlock", "unpin",
    },
    "label": {"clone", "create", "delete", "edit"},
    "pr": {
        "create", "new", "close", "comment", "edit", "lock", "merge", "ready", "reopen", "revert",
        "review", "unlock", "update-branch",
    },
    "project": {
        "close", "copy", "create", "delete", "edit", "field-create", "field-delete", "item-add",
        "item-archive", "item-create", "item-delete", "item-edit", "link", "mark-template", "unlink",
    },
    "release": {"create", "new", "delete", "delete-asset", "edit", "upload"},
    "repo": {"create", "new", "archive", "autolink", "delete", "deploy-key", "edit", "fork", "rename", "unarchive"},
    "ruleset": {"check"},
    "run": {"cancel", "delete", "rerun"},
    "ssh-key": {"add", "delete"},
    "variable": {"delete", "remove", "set"},
    "workflow": {"disable", "enable", "run"},
}
# A listed subcommand that is a group itself: what may follow it.
NESTED_VERBS = {
    ("issue", "artifact"): {"create", "new", "delete", "download", "edit", "list", "ls", "view"},
    ("repo", "autolink"): {"create", "new", "delete", "list", "ls", "view"},
    ("repo", "deploy-key"): {"add", "delete", "list", "ls"},
    ("repo", "gitignore"): {"list", "ls", "view"},
    ("repo", "license"): {"list", "ls", "view"},
}
CREATE_VERBS = {"create", "new"}
# The body would come from a browser, an editor, the server or the commits.
REFUSED_FLAGS = {
    "--web", "--editor", "--fill", "--fill-first", "--fill-verbose", "--generate-notes",
    "--notes-from-tag", "--recover",
}
# Of these, the ones whose text gh would take from the commits or the tag.
UNCHECKED_SOURCE_FLAGS = {"--fill", "--fill-first", "--fill-verbose", "--generate-notes", "--notes-from-tag"}
# Their short forms, by group: -e is --env in `variable`, -w is --allow-write in `repo`.
REFUSED_SHORT_FLAGS = {"pr": {"-w", "-e", "-T"}, "issue": {"-w", "-e", "-T"}, "gist": {"-w"}}
# Commands whose operands are files gh uploads: (leading operands that are not
# files, options with a value that only these commands have).
FILE_OPERANDS = {
    ("release", "create"): (1, {"--discussion-category", "--notes-start-tag", "--target"}),
    ("release", "new"): (1, {"--discussion-category", "--notes-start-tag", "--target"}),
    ("release", "upload"): (1, set()),
    ("gist", "create"): (0, {"--desc", "-d", "--filename", "-f"}),
    ("gist", "new"): (0, {"--desc", "-d", "--filename", "-f"}),
    ("ssh-key", "add"): (0, {"--type"}),
    ("gpg-key", "add"): (0, set()),
    ("repo", "deploy-key"): (1, set()),
    ("issue", "artifact"): (2, {"--type"}),
}
# These two are groups: only the subcommand named here uploads its operands.
FILE_OPERAND_SUBCOMMANDS = {("repo", "deploy-key"): {"add"}, ("issue", "artifact"): {"create", "new"}}
ATTACHED_LINK = (
    "The body links to a file that --attach names. gh is given a checked copy of the attachment, "
    "under another path, so it would not put the upload in place of the link. Take the link out of "
    "the body: gh adds the attachment at the end."
)


def next_word(args, start):
    """Find the next command or subcommand. Only a repository or host option
    may stand before it. gh hands anything else there to the subcommand, as
    an option or an operand (`gh release --clobber 1.0 upload notes.txt`), and
    runs an alias after --help or -h, which takes the next argument as its
    value. Return ("", len(args)) when there is none."""
    i = start
    while i < len(args):
        token = args[i]
        if token in {"-R", "--repo", "--hostname"}:
            i += 2
        elif token.startswith(("--repo=", "--hostname=")) or token.startswith("-R") and len(token) > 2:
            i += 1
        elif token and not token.startswith("-"):
            return token, i
        else:
            break
    return "", len(args)


def main():
    global TOOL_NAME
    if sys.argv[1:] in (["-h"], ["--help"]):
        print(__doc__)
        return 0
    executable, *args = sys.argv[1:]
    if not args or args in (["--help"], ["-h"], ["--version"]):
        return subprocess.call([executable, *args])
    family, command_start = next_word(args, 0)
    family = FAMILY_ALIASES.get(family, family)
    if family == "help":
        topic = args[command_start + 1:]
        if any(word.startswith("-") for word in topic) or topic[:1] and topic[0] not in HELP_TOPICS | HELP_GROUPS:
            return 1
    verb, verb_index = next_word(args, command_start + 1)
    unchecked = family in UNCHECKED_FAMILIES or verb in UNCHECKED_VERBS.get(family, ())
    status = None if unchecked else check_and_send(executable, args, family, verb, verb_index)
    if status is None:
        return subprocess.call([executable, *args])
    return status


def private_copy(source, temp):
    """Copy a regular file into a private directory of its own, under its own
    name. Return the copy, or None when the path is not a regular file. The
    copy is what is checked and what gh reads, so the file cannot change in
    between."""
    origin = Path(source)
    # Opening a pipe would wait for a writer.
    if not os.path.basename(source) or not origin.is_file():
        return None
    with origin.open("rb") as data:
        if not stat.S_ISREG(os.fstat(data.fileno()).st_mode):
            return None
        target = store = Path(tempfile.mkdtemp(dir=temp)) / origin.name
        if origin.is_symlink():
            # The checker also judges the name a link points to: keep both names.
            store = Path(tempfile.mkdtemp(dir=temp)) / origin.resolve().name
            target.symlink_to(store)
        with store.open("wb") as copy:
            shutil.copyfileobj(data, copy)
    return str(target)


# Where a link destination starts in Markdown: after `](` and after `[label]:`
# at the start of a line, or of a quote or a list item on it (`> [label]:`).
LINK_START = re.compile(r"\]\(\s*|^[ \t>*+\-0-9.)]*\[(?:\\.|[^\]\\\n])+\]:\s*", re.M)
# A destination without angle brackets: no space, and ( ) pairs three deep.
LINK_TARGET = r"(?:\\.|[^\s()\\])*"
for _ in range(3):
    LINK_TARGET = r"(?:\\.|[^\s()\\]|\(" + LINK_TARGET + r"\))*"
LINK_TARGET = re.compile(LINK_TARGET)
# No path is longer; a body of one long line is then read once, not once per link.
LINK_LENGTH = 4096


def link_targets(text):
    """The link destinations in Markdown text, as gh finds them: `](target)`,
    `](<target>)` and `[label]: target`."""
    for match in LINK_START.finditer(text):
        start = match.end()
        if text.startswith("<", start):
            end = text.find(">", start, start + LINK_LENGTH)
            if end > start:
                yield text[start + 1:end]
        else:
            yield LINK_TARGET.match(text, start, start + LINK_LENGTH).group()


def names_attachment(bodies, attached):
    """Whether a body links to an attached file. gh would put the upload in
    place of that link, and cannot: it is given the checked copy, under
    another path. `bodies` holds (text, directory of the body file or None)."""
    wanted = {os.path.normcase(os.path.abspath(name)) for name in attached}
    last = {os.path.basename(path) for path in wanted}
    for text, folder in bodies:
        for target in set(link_targets(text)):
            plain = re.sub(r"\\([!-/:-@\[-`{-~])", r"\1", target)
            for name in {target, plain, unquote(plain, errors="surrogateescape")}:
                try:
                    # A path to an attached file ends in its name: most links are
                    # dropped here, so a body of many links costs no path lookups.
                    if not any(part in os.path.normcase(name) for part in last):
                        continue
                    # gh reads a path in a body file from the file's directory, then from here.
                    found = {
                        os.path.normcase(os.path.abspath(os.path.join(base, name)))
                        for base in {folder or os.curdir, os.curdir}
                    }
                except ValueError:
                    # Not a path: a NUL in a body file that is not text.
                    continue
                if found & wanted:
                    return True
    return False


def sending_payload(args, family, verb, verb_index, temp):
    """Parse a sending command strictly. Return (texts, files, rewritten
    arguments), or None when the command is refused. The files are private
    copies, and the rewritten arguments name them.

    An option is `--long`, `--long=value`, `-x`, `-x value`, or `-xvalue` for
    the short options known here to take a value. Grouped short options
    (`-dF`) and `-x=value` are refused: which letters are options depends on
    the command."""
    command = (family, verb)
    fields = family == "api" or command == ("workflow", "run")
    body_flags = {"--body", "-b", "--notes"}
    # Options whose value is free text, so it may start with a dash.
    text_flags = body_flags | {
        "--title", "-t", "--subject", "--description", "--desc", "--name", "--text", "--readme", "--value",
        "-R", "--repo", "--hostname",
    }
    file_flags = {"--body-file", "--notes-file", "--input", "--attach", "--env-file", "--from-file"}
    field_flags = {"--field", "-F", "--raw-field", "-f"} if fields else set()
    refused = REFUSED_FLAGS | REFUSED_SHORT_FLAGS.get(family, set())
    if not fields:
        file_flags.add("-F")
    if family == "release":
        body_flags.add("-n")
    if family == "api":
        text_flags |= {"-X", "--method", "-H", "--header", "-q", "--jq"}
    if family in {"pr", "issue"}:
        refused.add("--template")
        if verb in {"close", "reopen"}:
            text_flags |= {"--comment", "-c"}
        if family == "pr" and verb in CREATE_VERBS:
            refused.add("-f")
    if command == ("variable", "set"):
        file_flags.add("-f")
    if command == ("workflow", "run"):
        # Inputs read from standard input are not checked here.
        refused.add("--json")
    if family == "repo" and verb in CREATE_VERBS:
        # These push a local repository.
        refused |= {"--source", "-s", "--push"}
    leading, operand_values = FILE_OPERANDS.get(command, (None, set()))
    if command in FILE_OPERAND_SUBCOMMANDS and next_word(args, verb_index + 1)[0] not in FILE_OPERAND_SUBCOMMANDS[command]:
        leading = None
    text_flags |= body_flags | operand_values
    value_flags = text_flags | file_flags | field_flags
    # Options that make gh read a file, the commits or a local repository. gh
    # knows options that take a value and are not listed here (`pr edit
    # --base`). After one of those gh reads the next argument as its value and
    # the one after as a new option, so a value or an operand written like one
    # of these is refused: `--title -Fnotes.md`.
    reading = file_flags | {"--field", "-F", "--template", "-T", "--recover"} | UNCHECKED_SOURCE_FLAGS
    reading |= refused & {"-f", "--source", "-s", "--push"}

    def reads_file(token):
        """Whether gh, taking the argument for options, could read a file, the
        commits or a local repository: --body-file=x, -F, -sFx, --fill."""
        if token.startswith("--"):
            return token.partition("=")[0] in reading
        # In `-sFx` gh reads each letter as an option until one takes a value.
        letters = re.match("-[A-Za-z]*", token).group()[1:] if token.startswith("-") else ""
        return any("-" + letter in reading for letter in letters)
    texts = args[:]
    files = []
    rewritten = args[:]
    operands = []
    seen = set()
    # has_body: a body option is given. has_value: it holds text or names a file.
    has_body = False
    has_value = False
    positional = False
    # The files --attach names, as the caller wrote them, and what may link to
    # one: (text, None) for an option's value, (copy, directory) for a file.
    attached = []
    bodies = []

    def add_file(at, before, name, after="", body=True):
        """Copy the file and name the copy in argument `at`; False when it is not a regular file."""
        copy = private_copy(name, temp)
        if copy is None:
            return False
        files.append(copy)
        if body:
            bodies.append((Path(copy), os.path.dirname(os.path.abspath(name))))
        else:
            attached.append(name)
        rewritten[at] = before + copy + after
        return True

    i = 0
    while i < len(args):
        token = args[i]
        if positional or token == "-" or not token.startswith("-"):
            if positional and leading is None and reads_file(token):
                return None
            if i > verb_index:
                operands.append((i, token))
            i += 1
            continue
        if token == "--":
            positional = True
            i += 1
            continue
        if token.startswith("--"):
            flag, separator, value = token.partition("=")
            inline = bool(separator)
        elif len(token) == 2:
            flag, inline, value = token, False, ""
        else:
            flag, inline, value = token[:2], True, token[2:]
            if flag not in value_flags or value.startswith("="):
                return None
        seen.add(flag)
        if flag in refused:
            return None
        if inline:
            texts.append(value)
        if flag not in value_flags:
            i += 1
            continue
        # What stands before the value in its argument: "--flag=", "-x" or nothing.
        before = token[:len(token) - len(value)] if inline else ""
        if not inline:
            i += 1
            if i >= len(args) or reads_file(args[i]):
                return None
            value = args[i]
        if flag in field_flags:
            key, separator, field = value.partition("=")
            if not separator and not (family == "api" and key.endswith("[]")):
                # Only `api` takes a field without a value: `key[]`, an empty array.
                return None
            # Only a typed field reads a file; a raw one sends "@name" as text.
            if flag in {"--field", "-F"} and field.startswith("@"):
                # "@-" is standard input, which only an option of its own passes.
                if field == "@-" or not add_file(i, before + key + "=@", field[1:]):
                    return None
            else:
                texts.append(field)
        elif flag in file_flags:
            has_body = has_value = True
            if flag == "--attach":
                name, separator, label = value.partition("#")
                if not add_file(i, before, name, separator + label, body=False):
                    return None
            elif value == "-":
                path = Path(temp) / "input"
                if not path.exists():
                    path.write_bytes(sys.stdin.buffer.read())
                    path.chmod(0o600)
                files.append(str(path))
                bodies.append((path, None))
                rewritten[i] = before + str(path)
            elif not add_file(i, before, value):
                return None
        elif flag in body_flags:
            has_body = True
            has_value = has_value or bool(value)
            bodies.append((value, None))
        i += 1
    if leading is not None:
        # Without a file operand gh reads standard input, which is not checked here.
        names = operands[leading:]
        if not names and family not in {"release", "issue"}:
            return None
        for at, name in names:
            separator = label = ""
            if family in {"release", "issue"}:
                name, separator, label = name.partition("#")
            if family == "issue" and re.match(r"https?://", name) and not os.path.lexists(name):
                # An artifact that is a link: text, checked with the arguments.
                continue
            if name == "-" or not add_file(at, "", name, separator + label):
                return None
        has_body = has_body or family == "gist"
    if attached and family in {"pr", "issue"}:
        texts_read = [
            (text.read_bytes().decode("utf-8", "surrogateescape") if isinstance(text, Path) else text, folder)
            for text, folder in bodies
        ]
        if names_attachment(texts_read, attached):
            print(ATTACHED_LINK, file=sys.stderr, flush=True)
            return None
    if command == ("variable", "set") and not has_value:
        # gh would read the value from standard input or ask for it.
        return None
    if command == ("agent-task", "create") and not has_body and not operands:
        return None
    has_body = has_body or command == ("pr", "review") and bool(seen & {"--approve", "-a"})
    # Deleting the last comment sends no text.
    has_body = has_body or verb == "comment" and "--delete-last" in seen
    if family in {"pr", "issue", "release", "gist"} and verb in CREATE_VERBS | {"comment", "review"} and not has_body:
        return None
    return texts, files, rewritten


def check_and_send(executable, args, family, verb, verb_index):
    """Check what the command sends. Return its exit status, 1 when it is refused,
    or None for a read-only command that passed: the caller runs it."""
    global TOOL_NAME
    read_only = family in READ_FAMILIES or verb in READ_VERBS.get(family, ())
    if not read_only and family != "api" and verb not in SEND_VERBS.get(family, ()):
        return 1
    if (family, verb) in NESTED_VERBS and next_word(args, verb_index + 1)[0] not in NESTED_VERBS[family, verb]:
        return 1
    checker = Path(__file__).with_name("check_publication.sh").as_posix()
    with tempfile.TemporaryDirectory(prefix="publication-") as temp:
        os.chmod(temp, 0o700)
        if read_only:
            # Text only, however an option holds it: --search=text, -Stext.
            texts, files, rewritten = args[:], [], args
            for token in args:
                if token.startswith("-"):
                    texts.append(token.partition("=")[2])
                    texts.extend(token[at:] for at in range(2, min(len(token), 10)))
        else:
            parsed = sending_payload(args, family, verb, verb_index, temp)
            if parsed is None:
                return 1
            texts, files, rewritten = parsed
        payload = Path(temp) / "text"
        # The bytes the caller passed, whatever the locale's encoding is.
        payload.write_bytes("\n".join(texts).encode("utf-8", "surrogateescape"))
        payload.chmod(0o600)
        for path in [str(payload), *files]:
            result = subprocess.run([BASH, checker, "--file", path], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            if result.returncode:
                for tool in ("Gitleaks", "Foxguard"):
                    if result.stderr.startswith((tool + " check failed.").encode()):
                        TOOL_NAME = tool
                return 1
        if read_only:
            return None
        # Standard input reaches gh only as the checked copy an option names:
        # what is left of it is not passed on.
        nothing = os.open(os.devnull, os.O_RDONLY)
        if nothing:
            os.dup2(nothing, 0)
            os.close(nothing)
        response = subprocess.run([executable, *rewritten], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        for name, data in (("stdout", response.stdout), ("stderr", response.stderr)):
            path = Path(temp) / name
            path.write_bytes(data)
            path.chmod(0o600)
            result = subprocess.run([BASH, checker, "--file", str(path)], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            if result.returncode:
                return 1
        sys.stdout.buffer.write(response.stdout)
        sys.stderr.buffer.write(response.stderr)
        return response.returncode


if __name__ == "__main__":
    try:
        status = main()
    except (OSError, ValueError):
        status = 1
    if status:
        subprocess.run([BASH, Path(__file__).with_name("security_notice.sh").as_posix(), TOOL_NAME], check=False)
    sys.exit(status)
