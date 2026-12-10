#!/usr/bin/env python3
"""Check that every GitHub configuration file in this repository parses.

    python3 scripts/check_workflow_yaml.py

Everything under .github/workflows and .github/actions is consumed by other
repositories, so a file that does not parse is a broken release for everyone
pinned to it -- and until this existed, nothing checked. .github/dependabot.yml
is covered for a different reason: a malformed one does not fail anything,
GitHub just stops opening update pull requests, which looks the same as having
nothing to update.

That is not hypothetical. `.github/actions/wp-plugin-check/action.yml` shipped
invalid: its heredoc bodies were written at column 0 inside an indented
`run: |` block, and a block scalar ends as soon as indentation drops below its
own. Both PyYAML and Ruby's Psych refused the file, while the repository's own
PR gate -- a release-tag check and a secret scan -- had nothing to say about it.

Parsing is stricter than PyYAML's default in three ways, each of which a
plain `yaml.safe_load` accepts without a word: a mapping that repeats a key
(PyYAML keeps the last value, so the earlier `run:` or `with:` silently
vanishes), a file with no document in it, and a document whose top level is
not a mapping. None of those is a workflow, an action or a dependabot config.

Reports every file that fails, not just the first, so one run names all of
them. A file that cannot be read or decoded counts as a failure too -- it is
just as broken for a consumer as one that will not parse. Exits non-zero if
any failed.
"""
from __future__ import annotations

import glob
import sys
from pathlib import Path

try:
    import yaml
except ImportError:  # pragma: no cover
    sys.exit("pyyaml is required: pip install pyyaml")

ROOT = Path(__file__).resolve().parent.parent


class _UniqueKeyLoader(yaml.SafeLoader):
    """SafeLoader that refuses a mapping which repeats a key."""


def _construct_unique_mapping(loader, node, deep=False):
    seen = set()
    for key_node, _ in node.value:
        if key_node.tag == "tag:yaml.org,2002:merge":
            continue  # `<<: *anchor`; construct_mapping flattens those
        # A scalar key is compared as written, with its tag: `on:` and `yes:`
        # both construct to True under YAML 1.1 but are different keys to
        # GitHub, which does not apply those conversions.
        if isinstance(key_node, yaml.ScalarNode):
            key = (key_node.tag, key_node.value)
        else:
            key = loader.construct_object(key_node, deep=deep)
        try:
            duplicate = key in seen
        except TypeError:  # an unhashable key; the base constructor reports it
            break
        if duplicate:
            raise yaml.constructor.ConstructorError(
                "while constructing a mapping",
                node.start_mark,
                f"found duplicate key {key!r}",
                key_node.start_mark,
            )
        seen.add(key)
    return loader.construct_mapping(node, deep=deep)


_UniqueKeyLoader.add_constructor(
    yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, _construct_unique_mapping
)


def _load(text):
    """Parse one document with _UniqueKeyLoader, the steps yaml.load takes."""
    loader = _UniqueKeyLoader(text)
    try:
        return loader.get_single_data()
    finally:
        loader.dispose()


PATTERNS = (
    ".github/workflows/*.yml",
    ".github/workflows/*.yaml",
    ".github/actions/*/action.yml",
    ".github/actions/*/action.yaml",
    # Included because a malformed dependabot.yml does not fail anything --
    # GitHub simply stops opening update pull requests, which looks identical
    # to having nothing to update.
    ".github/dependabot.yml",
    ".github/dependabot.yaml",
)


def main() -> int:
    paths = sorted(
        {p for pattern in PATTERNS for p in glob.glob(str(ROOT / pattern))}
    )
    if not paths:
        print("no GitHub configuration files found", file=sys.stderr)
        return 1

    failed = []
    for path in paths:
        try:
            document = _load(Path(path).read_text(encoding="utf-8"))
        except yaml.YAMLError as exc:
            failed.append((path, "is not valid YAML", exc))
        except (OSError, UnicodeDecodeError) as exc:
            # A file that cannot be read or decoded is just as broken for a
            # consumer as one that will not parse. Catching only YAMLError
            # would end the run in a traceback and report nothing, which is
            # the opposite of naming every bad file in one pass.
            failed.append((path, "could not be read", exc))
        else:
            if document is None:
                failed.append((path, "has no YAML document", "the file is empty"))
            elif not isinstance(document, dict):
                failed.append(
                    (
                        path,
                        "is not a mapping",
                        f"top level is a {type(document).__name__}",
                    )
                )

    for path, problem, exc in failed:
        rel = Path(path).relative_to(ROOT)
        # Workflow commands are line-based, and PyYAML's messages are usually
        # several lines. An unescaped newline truncates the annotation and
        # spills the remainder into the log as loose text, so collapse it.
        detail = " ".join(str(exc).split())
        # ::error:: so the failure is annotated on the file in the PR diff.
        print(f"::error file={rel}::{rel} {problem}: {detail}", file=sys.stderr)

    if failed:
        print(f"\n{len(failed)} of {len(paths)} file(s) failed to parse.", file=sys.stderr)
        return 1

    print(f"{len(paths)} GitHub configuration files parse.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
