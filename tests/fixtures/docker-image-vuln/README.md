# docker-image-vuln

An image that fails a Trivy image scan on purpose, on one platform only.
The `linux/arm64` image holds the package metadata of `urllib3` 1.26.4, which
has a published HIGH advisory fixed in 1.26.5. The `linux/amd64` image holds
a text file. No package is installed and nothing in the image runs.

Build it for both platforms. Trivy reads the first image of an OCI layout,
`linux/amd64`, so a scan that does not walk every platform finds nothing
here and is not the scan `docker-multiarch.yml` gates a push on.

Do not bump the version. `docker-image-clean` is the counterpart: the same
shape with nothing to find on either platform.
