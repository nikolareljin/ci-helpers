#!/usr/bin/env python3
"""Check a source directory before docforge reads it with the provider key.

    <python> -I check_source.py ROOT SRC CONFIG ALLOW_ENDPOINT

ROOT is the checkout, SRC the source directory under it, CONFIG the
`config` input (relative to SRC; empty: the first of the four names
docforge looks for in SRC), and ALLOW_ENDPOINT `true` or `false` (the
`allow_custom_endpoint` input).

The config file is resolved here, once, to its real path inside ROOT. That
path is the file this check reads and the one line it prints on stdout
(empty when SRC holds no config), and scripts/docs_refresh.sh hands the
same path to docforge as `--config`, so docforge resolves nothing itself.

docforge runs as the same user as the key: any file it reads, such as
/proc/self/environ, could hold it, and it sends what it reads to the
host the config names. So the config is refused unless everything in it
is known:
- a key that is not in KEYS, at the top level or in a section. KEYS is
  what docforge 0.1.0 reads (generate.py, src/providers/__init__.py).
- a value of another type than the key takes, a `context.sections` entry
  that is not one of docforge's ten section names, and
  `notebooklm_upload.enabled` other than false.
- `ai.base_url` other than the provider's own host, and any provider but
  github, groq, anthropic, together and openrouter (openai_compat and
  ollama take any URL), unless ALLOW_ENDPOINT is `true`.
- a `prompts` path, or `output.dir`, that is absolute or has a `..`
  segment, and a `prompts` path that exists and is not a regular file
  whose real path is inside ROOT: docforge sends the prompt file to the
  provider. Both the path and the one docforge tries with
  `vendor/docforge/` removed are checked, and so are the default paths
  when `prompts` names none. docs_refresh.sh always passes --output-dir,
  so `output.dir` is never used.
- a symlink under SRC to a directory, or one that resolves outside SRC:
  docforge follows it and puts the file in the context it sends, such as
  /proc/self/environ or a file of the checkout outside SRC.
- a config file that is not a regular file inside ROOT.

Exit 0 when nothing is refused, 1 with one message per finding, 2 on usage.
"""
import os
import sys

import yaml

# docforge 0.1.0, generate.py _DEFAULT_CONFIG_NAMES, in its order.
CONFIG_NAMES = (".docforge.yml", ".docforge.yaml", "docforge.yml", "docforge.yaml")
# docforge 0.1.0, generate.py _DEFAULT_CONFIG: used when `prompts` omits a key.
DEFAULT_PROMPTS = {
    "developer": "vendor/docforge/prompts/developer.md",
    "enduser": "vendor/docforge/prompts/enduser.md",
}
# docforge 0.1.0, src/providers/__init__.py. anthropic takes no base_url.
FIXED_HOSTS = {
    "github": "https://models.inference.ai.azure.com",
    "groq": "https://api.groq.com/openai/v1",
    "together": "https://api.together.xyz/v1",
    "openrouter": "https://openrouter.ai/api/v1",
    "anthropic": None,
}
# docforge 0.1.0, src/analyzer.py RepoAnalyzer.extract: a name, never a path.
SECTIONS = ("readme", "manifests", "routes", "cli", "config", "tests", "docker", "makefile", "scripts", "git_log")


def scalar(v):
    return v is None or isinstance(v, (str, int, float))


def text(v):
    return isinstance(v, str)


def count(v):
    return isinstance(v, int) and not isinstance(v, bool) and v > 0


def flag(v):
    return isinstance(v, bool)


def sections(v):
    return isinstance(v, list) and all(isinstance(s, str) and s in SECTIONS for s in v)


def generate(v):
    return isinstance(v, str) and v in ("developer", "user", "both")


def off(v):
    return v is False


# Every key docforge 0.1.0 reads from its config, with the values it takes:
# main() in generate.py, create_provider() in src/providers/__init__.py and
# _DEFAULT_CONFIG (project.language is there and read by nothing).
KEYS = {
    "project": {"name": scalar, "description": scalar, "language": scalar},
    "ai": {"provider": text, "model": text, "max_tokens": count, "base_url": text,
           "aws_region": text, "aws_profile": text},
    "context": {"max_context_kb": count, "sections": sections},
    "output": {"dir": text, "generate": generate, "notebooklm": flag},
    "prompts": {"developer": text, "enduser": text},
    "notebooklm_upload": {"enabled": off, "project_number": scalar, "notebook_id": scalar,
                          "location": scalar, "endpoint_location": scalar, "source_prefix": scalar},
}
WANTS = {
    scalar: "text or a number", text: "text", count: "a whole number above 0", flag: "true or false",
    sections: "a list of " + ", ".join(SECTIONS), generate: "developer, user or both",
    off: "false: this workflow uploads nothing to NotebookLM",
}


def show(value):
    """A config key or value for a message: one line of printable ASCII."""
    s = value if isinstance(value, str) else repr(value)
    s = "".join(c if " " <= c <= "~" else "?" for c in s)
    return s if len(s) <= 120 else s[:117] + "..."


def inside(path, root):
    real = os.path.realpath(path)
    return real == root or real.startswith(root + os.sep)


def plain_relative(value):
    return bool(value) and not os.path.isabs(value) and ".." not in value.replace("\\", "/").split("/")


def resolve(root, src, config):
    """The config docforge is to read: (real path or None, error or None)."""
    path = None
    if config:
        path = os.path.join(src, config)
    else:
        # generate.py _load_config: the first name that exists in --repo-path.
        for name in CONFIG_NAMES:
            if os.path.exists(os.path.join(src, name)):
                path = os.path.join(src, name)
                break
    if path is None:
        return None, None
    rel = os.path.relpath(path, root)
    real = os.path.realpath(path)
    if not inside(real, root) or not os.path.isfile(real) or os.path.islink(real):
        return None, f"the docforge config '{show(rel)}' is not a regular file inside the checkout."
    if any(c < " " or c == "\x7f" for c in real):
        return None, f"the path of the docforge config '{show(rel)}' holds a control character."
    return real, None


def check(root, src, config, allow):
    """(findings, the real path of the config or None)."""
    errs = []
    root = os.path.realpath(root)
    src = os.path.realpath(src)

    for dirpath, dirnames, filenames in os.walk(src):
        dirnames[:] = [d for d in dirnames if not (dirpath == src and d == ".git")]
        for name in dirnames + filenames:
            p = os.path.join(dirpath, name)
            if not os.path.islink(p):
                continue
            if os.path.isdir(p):
                errs.append(f"'{show(os.path.relpath(p, root))}' is a symlink to a directory; docforge would read through it.")
            elif not inside(p, src):
                errs.append(f"'{show(os.path.relpath(p, root))}' is a symlink that resolves outside the source directory; docforge would read it.")

    real, err = resolve(root, src, config)
    if err:
        return errs + [err], None
    if real is None:
        # docforge runs on its defaults, which read the default prompt paths.
        return errs + check_prompts(root, {}, "the default config"), None
    rel = os.path.relpath(real, root)
    # Read through the resolved path, under ROOT, and through no other.
    if os.path.commonpath([real, root]) != root:
        return errs + [f"the docforge config '{show(rel)}' is not inside the checkout."], None
    try:
        with open(os.path.join(root, rel), encoding="utf-8") as f:
            cfg = yaml.safe_load(f)
    except (OSError, UnicodeDecodeError, yaml.YAMLError) as exc:
        return errs + [f"cannot read the docforge config '{show(rel)}': {show(str(exc))}"], None
    if cfg is None:
        cfg = {}
    if not isinstance(cfg, dict):
        return errs + [f"the docforge config '{show(rel)}' is not a mapping."], None
    return errs + check_config(root, cfg, show(rel), allow), real


def check_config(root, cfg, rel, allow):
    errs = []
    for top, value in cfg.items():
        if not isinstance(top, str) or top not in KEYS:
            errs.append(f"'{show(top)}' in '{rel}' is not a key docforge 0.1.0 reads; the config is refused.")
            continue
        if not isinstance(value, dict):
            errs.append(f"'{top}' in '{rel}' is not a mapping.")
            continue
        for key, item in value.items():
            if not isinstance(key, str) or key not in KEYS[top]:
                errs.append(f"'{top}.{show(key)}' in '{rel}' is not a key docforge 0.1.0 reads; the config is refused.")
            elif not KEYS[top][key](item):
                errs.append(f"{top}.{key} in '{rel}' is '{show(item)}'; it must be {WANTS[KEYS[top][key]]}.")

    def section(name):
        value = cfg.get(name)
        return value if isinstance(value, dict) else {}

    ai = section("ai")
    provider = ai.get("provider", "github")
    base_url = ai.get("base_url", "")
    if isinstance(provider, str) and isinstance(base_url, str):
        if allow:
            if base_url and not base_url.startswith(("https://", "http://")):
                errs.append(f"ai.base_url '{show(base_url)}' in '{rel}' is not an http or https URL.")
        elif provider not in FIXED_HOSTS:
            errs.append(
                f"'{rel}' names ai.provider '{show(provider)}', which sends the key to any base_url. "
                "Use github, groq, anthropic, together or openrouter, or set allow_custom_endpoint: true."
            )
        elif base_url and base_url != FIXED_HOSTS[provider]:
            errs.append(
                f"'{rel}' sets ai.base_url '{show(base_url)}' for '{provider}'; the key would go there. "
                "Remove it, or set allow_custom_endpoint: true."
            )

    out_dir = section("output").get("dir")
    if isinstance(out_dir, str) and not plain_relative(out_dir):
        errs.append(f"output.dir '{show(out_dir)}' in '{rel}' must be relative, without '..'.")

    return errs + check_prompts(root, section("prompts"), rel)


def check_prompts(root, prompts, rel):
    errs = []
    for key, default in DEFAULT_PROMPTS.items():
        value = prompts.get(key, default)
        if not isinstance(value, str):
            continue  # check_config reported the type
        # generator._load_prompt also tries the path with `vendor/docforge/`
        # removed: `.vendor/docforge/./x` becomes `../x`, and
        # `vendor/docforge//etc/x` becomes `/etc/x`.
        for cand in dict.fromkeys((value, value.replace("vendor/docforge/", ""))):
            if not plain_relative(cand):
                errs.append(f"prompts.{key} '{show(value)}' in '{rel}' must be relative to the checkout, without '..'.")
                break
            # docforge opens it relative to its working directory, the checkout.
            p = os.path.join(root, cand)
            if os.path.lexists(p) and (not inside(p, root) or not os.path.isfile(p)):
                errs.append(f"prompts.{key} '{show(value)}' in '{rel}' is not a regular file inside the checkout.")
                break
    return errs


def main(argv):
    if len(argv) != 5 or argv[4] not in ("true", "false"):
        print("usage: check_source.py ROOT SRC CONFIG true|false", file=sys.stderr)
        return 2
    errs, real = check(argv[1], argv[2], argv[3], argv[4] == "true")
    for e in errs:
        print(f"::error::docs_refresh: {e}", file=sys.stderr)
    if errs:
        return 1
    print(real or "")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
