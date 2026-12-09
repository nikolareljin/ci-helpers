# netlify-deploy fixture

The project directory `tests/netlify_deploy_verdicts.sh` and the
`netlify-deploy` self-test legs pack and check. `site/` is the directory
that is deployed: a static site with a `_redirects` and a `_headers` file.
`netlify.toml` holds build settings only, which the deploy does not read.
The site ID the tests pass names nothing on Netlify; no test deploys there.
`site/latest.html` is a relative symlink, `site/.buildinfo` starts with a
dot, `site/.well-known` is the one dot name that is deployed and
`site/drafts` is excluded, so a payload that keeps a link, a dot file or an
excluded directory, or loses `.well-known`, fails a test.
