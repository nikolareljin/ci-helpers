# alicloud-deploy fixture

A static site for the `alicloud-deploy.yml` self-test legs and
`tests/alicloud_deploy_verdicts.sh`.

`site/` is the publish directory. Packed: `index.html`, `404.html`,
`assets/app.css`, `assets/app.js`, `.well-known/security.txt` and
`latest.html` (a symlink, packed as the file it points at). Not packed:
`.buildinfo` (a dot name) and `drafts/` (left out with `payload_excludes`
by the tests).
