# ssh-deploy fixture

The tree `tests/ssh_deploy_verdicts.sh` and the `ssh-deploy` self-test legs
pack and send. `site/bin/run.sh` is executable, `site/latest` is a relative
symlink and `site/drafts` is excluded, so a payload that loses a mode, a
link or an exclude fails a test.
