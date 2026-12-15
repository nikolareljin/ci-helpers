# No base image and no RUN: the build needs no emulation and no pull, and the
# scan result depends on one file only, never on the CVE state of a base.
# The file is the metadata pip writes for an installed urllib3 1.26.4, which
# has a published HIGH advisory fixed in 1.26.5. Do not bump it.
#
# Only the linux/arm64 image holds it. Trivy reads the first image of a
# layout, linux/amd64 here, so a scan that stops there passes this fixture.
FROM scratch

ARG TARGETARCH
COPY ${TARGETARCH}/ /app/
