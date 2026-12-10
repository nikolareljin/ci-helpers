# artifactory-publish fixture

The directory the `artifactory-publish` self-test leg collects from. Its
build command writes `dist/fixture-0.0.1.txt`; nothing here is uploaded. The
dry run asks releases.jfrog.io, with no credential, whether the file exists
in a repository key that does not exist there.
