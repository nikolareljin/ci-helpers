# artifactory-publish fixture

The directory the `artifactory-publish` self-test leg collects from. Its
build command writes `dist/fixture-0.0.1.txt`; nothing here is uploaded. The
dry run asks releases.jfrog.io, with no credential, whether the file exists
in a repository key that does not exist there. That leg needs the host:
the reusable workflow's publish job runs on a fresh runner, where the
stand-in of tests/artifactory_publish_verdicts.sh is not. When it fails with
`no answer` or a 5xx for `GET releases.jfrog.io/...`, the host was
unreachable; rerun the job.
