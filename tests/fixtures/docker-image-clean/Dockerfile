# No base image and no RUN: nothing to pull, nothing to emulate, and no
# package for a vulnerability scan to report, today or later. The legs that
# need a scan to pass build this; docker-image-vuln is the one that must fail.
FROM scratch

COPY hello.txt /hello.txt
