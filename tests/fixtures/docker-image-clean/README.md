# docker-image-clean

An image with no base and one text file. A vulnerability scan has no package
to report in it, so a leg that pushes only after a clean scan can pass
whatever advisories are published later. `docker-image-vuln` is its
counterpart and must fail the same scan.
