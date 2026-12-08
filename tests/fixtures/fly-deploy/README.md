# fly-deploy fixture

The app directory `tests/fly_deploy_verdicts.sh` and the `fly-deploy`
self-test legs pack and check. `fly.toml` names an app that does not exist;
no test deploys it. `bin/run.sh` is executable, `latest` is a relative
symlink and `drafts` is excluded, so a payload that loses a mode, a link or
an exclude fails a test.
