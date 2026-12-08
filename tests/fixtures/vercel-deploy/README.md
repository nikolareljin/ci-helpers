# vercel-deploy fixture

The project directory `tests/vercel_deploy_verdicts.sh`,
`tests/vercel_deploy_real_cli.sh` and the `vercel-deploy` self-test legs
build, pack and check. It is a static site with no framework: `vercel build`
copies `public/` into `.vercel/output/static` and compiles `vercel.json`
into `.vercel/output/config.json`. The project and team IDs the tests pass
name nothing on Vercel; no test deploys there. `bin/run.sh` is executable,
`latest` is a relative symlink and `drafts` is excluded, so a payload that
loses a mode, a link or an exclude fails a test.
