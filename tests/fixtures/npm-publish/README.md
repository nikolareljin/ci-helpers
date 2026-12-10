# npm-publish fixture

The package `tests/npm_publish_verdicts.sh` and the `npm-publish` self-test
legs pack. Its `prepublishOnly`, `publish` and `postpublish` scripts exit 1,
so a publish that runs the package's lifecycle scripts fails a test. It is
never published to registry.npmjs.org; the tests publish it to a stand-in
registry on 127.0.0.1 (`tests/npm_registry_stub.py`).
