# python-vuln

A fixture that fails three scans on purpose:

| file | tool | why it fails |
|---|---|---|
| `requirements.txt` | `pip-audit` | `urllib3` and `Jinja2` pinned to versions with published advisories |
| `app/unsafe.py.in` | `bandit` | `subprocess.call(..., shell=True)`, B602, high severity |
| `app/web.py.in` | CodeQL | a Flask request parameter reaching `os.system`, `py/command-line-injection`, in the default suite |

Do not bump the pins and do not fix the modules. They are what make the green
legs mean something: a scanner that finds nothing here is not scanning.

**One file could not serve all three.** bandit is syntactic -- `shell=True` is
enough on its own -- while CodeQL is taint-based and needs a source, and a
function parameter is not one. `app/unsafe.py` produces nothing in CodeQL and
`app/web.py` needs no packages installed, because CodeQL models Flask itself.
A fixture proves only the tool it was built for.

The two modules are stored as `.py.in` and copied to `.py` by the leg that
scans them, so a scan of the whole repository does not report them. The copies
are ignored by `.gitignore`.

This fixture is scanned by this repository's own weekly Trivy run as well, the
same way `tests/fixtures/go-vuln` is, so its advisories appear in the Security
tab by design.

## Do not write the word `nosec` in `app/unsafe.py.in`

The first version of this fixture ended the offending line with
`# nosec-free on purpose`. Bandit reads `# nosec` anywhere in a comment as a
suppression marker, so it reported the file clean and the leg asserting a
failure passed for the wrong reason. Measured: with that comment `bandit -q -r
. -ll` exits 0 and reports nothing; without it, `B602`, high severity, exit 1.

## The leg installs PyYAML before it reads the preset

`actions/setup-python` puts its own interpreter first on the PATH, and that one
has no PyYAML -- the runner's system `python3` does. Every other leg in the
suite parses workflow files with the system interpreter and gets away without
the install; the one that sets up Python first does not.
