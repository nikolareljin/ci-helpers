#!/usr/bin/env python3
"""Check a source directory before docforge reads it with the provider key.

    <python> -I check_source.py ROOT SRC CONFIG ALLOW_ENDPOINT

ROOT is the checkout, SRC the source directory under it, CONFIG the
`config` input (empty: the names docforge looks for in SRC), and
ALLOW_ENDPOINT `true` or `false` (the `allow_custom_endpoint` input).

Refused, because each one sends the key, or a file holding it, somewhere
the caller did not choose in the workflow file:
- `ai.base_url` other than the provider's own host, and any provider but
  github, groq, anthropic, together and openrouter (openai_compat and
  ollama take any URL), unless ALLOW_ENDPOINT is `true`.
- a `prompts` path that is absolute, has a `..` segment, or resolves
  outside ROOT: docforge sends the prompt file to the provider. Both the
  path and the one docforge tries with `vendor/docforge/` removed are
  checked, and so are the default paths when `prompts` names none.
- a symlink under SRC to a directory, or one that resolves outside SRC:
  docforge follows it and puts the file in the context it sends, such as
  /proc/self/environ or a file of the checkout outside SRC.
- a config file that is not a regular file inside ROOT.

Exit 0 when nothing is refused, 1 with one message per finding, 2 on usage.
"""
import os
import sys

import yaml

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


def inside(path, root):
    real = os.path.realpath(path)
    return real == root or real.startswith(root + os.sep)


def check(root, src, config, allow):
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
                errs.append(f"'{os.path.relpath(p, root)}' is a symlink to a directory; docforge would read through it.")
            elif not inside(p, src):
                errs.append(f"'{os.path.relpath(p, root)}' is a symlink that resolves outside the source directory; docforge would read it.")

    path = None
    if config:
        path = os.path.join(src, config)
    else:
        for name in CONFIG_NAMES:
            if os.path.exists(os.path.join(src, name)):
                path = os.path.join(src, name)
                break
    if path is None:
        # docforge runs on its defaults, which read the default prompt paths.
        return errs + check_prompts(root, {}, "the default config")
    rel = os.path.relpath(path, root)
    if not inside(path, root) or not os.path.isfile(path):
        return errs + [f"the docforge config '{rel}' is not a regular file inside the checkout."]
    # Read through the resolved path, under ROOT, and through no other.
    real = os.path.realpath(path)
    if os.path.commonpath([real, root]) != root:
        return errs + [f"the docforge config '{rel}' is not inside the checkout."]
    try:
        with open(os.path.join(root, os.path.relpath(real, root)), encoding="utf-8") as f:
            cfg = yaml.safe_load(f) or {}
    except (OSError, UnicodeDecodeError, yaml.YAMLError) as exc:
        return errs + [f"cannot read the docforge config '{rel}': {exc}"]
    if not isinstance(cfg, dict):
        return errs + [f"the docforge config '{rel}' is not a mapping."]

    ai = cfg.get("ai") or {}
    if not isinstance(ai, dict):
        errs.append(f"'ai' in '{rel}' is not a mapping.")
        ai = {}
    provider = ai.get("provider", "github")
    base_url = ai.get("base_url") or ""
    if not isinstance(provider, str):
        errs.append(f"ai.provider in '{rel}' is not a name.")
    elif not allow:
        if provider not in FIXED_HOSTS:
            errs.append(
                f"'{rel}' names ai.provider '{provider}', which sends the key to any base_url. "
                "Use github, groq, anthropic, together or openrouter, or set allow_custom_endpoint: true."
            )
        elif base_url and base_url != FIXED_HOSTS[provider]:
            errs.append(
                f"'{rel}' sets ai.base_url '{base_url}' for '{provider}'; the key would go there. "
                "Remove it, or set allow_custom_endpoint: true."
            )

    return errs + check_prompts(root, cfg.get("prompts") or {}, rel)


def check_prompts(root, prompts, rel):
    errs = []
    if not isinstance(prompts, dict):
        errs.append(f"'prompts' in '{rel}' is not a mapping.")
        prompts = {}
    for key, default in DEFAULT_PROMPTS.items():
        value = prompts.get(key, default)
        if not isinstance(value, str):
            errs.append(f"prompts.{key} in '{rel}' is not a path.")
            continue
        # generator._load_prompt also tries the path with `vendor/docforge/`
        # removed: `.vendor/docforge/./x` becomes `../x`, and
        # `vendor/docforge//etc/x` becomes `/etc/x`.
        for cand in dict.fromkeys((value, value.replace("vendor/docforge/", ""))):
            parts = cand.replace("\\", "/").split("/")
            if os.path.isabs(cand) or ".." in parts:
                errs.append(f"prompts.{key} '{value}' in '{rel}' must be relative to the checkout, without '..'.")
                break
            # docforge opens it relative to its working directory, the checkout.
            p = os.path.join(root, cand)
            if os.path.lexists(p) and (not inside(p, root) or not os.path.isfile(p)):
                errs.append(f"prompts.{key} '{value}' in '{rel}' is not a regular file inside the checkout.")
                break
    return errs


def main(argv):
    if len(argv) != 5 or argv[4] not in ("true", "false"):
        print("usage: check_source.py ROOT SRC CONFIG true|false", file=sys.stderr)
        return 2
    errs = check(argv[1], argv[2], argv[3], argv[4] == "true")
    for e in errs:
        print(f"::error::docs_refresh: {e}", file=sys.stderr)
    return 1 if errs else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
