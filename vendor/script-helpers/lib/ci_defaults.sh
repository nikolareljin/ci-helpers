#!/usr/bin/env bash
# Module: ci_defaults
# Centralized default versions for Docker images used by ci_*.sh scripts.
#
# All ci_*.sh scripts source these values as their defaults. CLI flags
# (--version, --image, --digest) still override them at runtime.
#
# HOW TO UPDATE
# -------------
# 1. Check the latest stable versions:
#      Node:     https://hub.docker.com/_/node/tags  (pick LTS + Debian codename)
#      Python:   https://hub.docker.com/_/python/tags (pick 3.x-slim)
#      Flutter:  https://github.com/cirruslabs/docker-images-flutter/pkgs/container/flutter
#      Gradle:   https://hub.docker.com/_/gradle/tags (pick version-jdkNN)
#      Go:       https://hub.docker.com/_/golang/tags (pick 1.x)
#      Gitleaks: https://github.com/gitleaks/gitleaks/releases
#      WordPress: https://hub.docker.com/_/wordpress/tags (pick X.Y.Z-phpN.N-apache)
#      Wrangler: https://www.npmjs.com/package/wrangler?activeTab=versions
#      foxguard: https://github.com/0sec-labs/foxguard/releases (and its checksums.txt)
#      actionlint: https://github.com/rhysd/actionlint/releases (and its checksums.txt)
#
# 2. Update the version variables below.
# 3. Commit with: git commit -m "chore: bump ci default versions"
# 4. Run sync_script_helpers.sh in consuming repos to propagate the change.
#
# LAST UPDATED: 2026-12-07

# -- Node.js --
CI_DEFAULT_NODE_VERSION="${CI_DEFAULT_NODE_VERSION:-24-bookworm}"
CI_DEFAULT_NODE_IMAGE="${CI_DEFAULT_NODE_IMAGE:-node}"
# Node.js installed on a host by lib/deps.sh: this major, from the distribution
# when it has it, else from NodeSource's apt repository (brew node@<major> on
# macOS). The repository key is used only when it is exactly this fingerprint.
# Sources for the fingerprint (2026-11-20), all three the same key:
#   - the key served at https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key,
#     the URL scripts/deb/setup_24.x in https://github.com/nodesource/distributions reads;
#   - https://keyserver.ubuntu.com, looked up by the e-mail in the key's user ID;
#   - the signature on https://deb.nodesource.com/node_24.x/dists/nodistro/InRelease.
# Bump the major only after checking that node_<major>.x is signed by this key.
CI_DEFAULT_NODE_APT_MAJOR="${CI_DEFAULT_NODE_APT_MAJOR:-24}"
CI_DEFAULT_NODESOURCE_APT_FPR="${CI_DEFAULT_NODESOURCE_APT_FPR:-6F71F525282841EEDAF851B42F59B5F99B1BE0B4}"

# -- Python --
CI_DEFAULT_PYTHON_VERSION="${CI_DEFAULT_PYTHON_VERSION:-3.12-slim}"
CI_DEFAULT_PYTHON_IMAGE="${CI_DEFAULT_PYTHON_IMAGE:-python}"

# -- Flutter --
CI_DEFAULT_FLUTTER_VERSION="${CI_DEFAULT_FLUTTER_VERSION:-3.38.8}"
CI_DEFAULT_FLUTTER_IMAGE="${CI_DEFAULT_FLUTTER_IMAGE:-ghcr.io/cirruslabs/flutter}"

# -- Gradle (Kotlin / Android) --
CI_DEFAULT_GRADLE_VERSION="${CI_DEFAULT_GRADLE_VERSION:-8.7-jdk17}"
CI_DEFAULT_GRADLE_IMAGE="${CI_DEFAULT_GRADLE_IMAGE:-gradle}"

# -- Go --
CI_DEFAULT_GO_VERSION="${CI_DEFAULT_GO_VERSION:-1.22}"
CI_DEFAULT_GO_IMAGE="${CI_DEFAULT_GO_IMAGE:-golang}"

# -- Legacy bash (macOS compatibility gate) --
# macOS ships bash 3.2 as /bin/bash and always will, for licensing reasons. This
# image is how the suite is run against that shell from a Linux box, so the
# 3.2-safe idioms in lib/ are verified without needing a Mac.
CI_DEFAULT_BASH32_VERSION="${CI_DEFAULT_BASH32_VERSION:-3.2}"
CI_DEFAULT_BASH32_IMAGE="${CI_DEFAULT_BASH32_IMAGE:-bash}"

# -- WordPress stack (scripts/ci_wp_smoke.sh) --
# The WordPress and database images of the smoke-test stack; wp-cli comes from
# CI_DEFAULT_WP_CLI_IMAGE below. The WordPress image is an apache variant of
# the official image: its pages are loaded inside the container.
CI_DEFAULT_WP_IMAGE="${CI_DEFAULT_WP_IMAGE:-wordpress:7.1.3-php8.4-apache}"
CI_DEFAULT_WP_DB_IMAGE="${CI_DEFAULT_WP_DB_IMAGE:-mariadb:10.11}"

# -- WP-CLI (scripts/ci_wp_make_pot.sh --runner docker, scripts/ci_wp_smoke.sh) --
CI_DEFAULT_WP_CLI_IMAGE="${CI_DEFAULT_WP_CLI_IMAGE:-wordpress:cli-2.12-php8.3}"

# -- WordPress and MariaDB (the real WordPress cases of tests/ci_wp_block_asset_deps_test.sh) --
# The floor is a WordPress 6.5, which has no react-jsx-runtime script handle;
# the other is a 6.6, the first release line with it. The cases run only when
# all are pulled.
CI_DEFAULT_WP_TEST_FLOOR_IMAGE="${CI_DEFAULT_WP_TEST_FLOOR_IMAGE:-wordpress:6.5.5-php8.3-apache}"
CI_DEFAULT_WP_TEST_IMAGE="${CI_DEFAULT_WP_TEST_IMAGE:-wordpress:6.6.2-php8.3-apache}"
CI_DEFAULT_WP_TEST_DB_IMAGE="${CI_DEFAULT_WP_TEST_DB_IMAGE:-mariadb:10.11}"

# -- Gitleaks (security scanning) --
CI_DEFAULT_GITLEAKS_VERSION="${CI_DEFAULT_GITLEAKS_VERSION:-v8.30.1}"
CI_DEFAULT_GITLEAKS_IMAGE="${CI_DEFAULT_GITLEAKS_IMAGE:-zricethezav/gitleaks}"
# The release archives lib/gitleaks.sh installs on a host without gitleaks,
# copied from gitleaks_8.30.1_checksums.txt (the release's asset digests agree).
CI_DEFAULT_GITLEAKS_SHA256_LINUX_X64="${CI_DEFAULT_GITLEAKS_SHA256_LINUX_X64:-551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb}"
CI_DEFAULT_GITLEAKS_SHA256_LINUX_ARM64="${CI_DEFAULT_GITLEAKS_SHA256_LINUX_ARM64:-e4a487ee7ccd7d3a7f7ec08657610aa3606637dab924210b3aee62570fb4b080}"
CI_DEFAULT_GITLEAKS_SHA256_DARWIN_X64="${CI_DEFAULT_GITLEAKS_SHA256_DARWIN_X64:-dfe101a4db2255fc85120ac7f3d25e4342c3c20cf749f2c20a18081af1952709}"
CI_DEFAULT_GITLEAKS_SHA256_DARWIN_ARM64="${CI_DEFAULT_GITLEAKS_SHA256_DARWIN_ARM64:-b40ab0ae55c505963e365f271a8d3846efbc170aa17f2607f13df610a9aeb6a5}"
CI_DEFAULT_GITLEAKS_SHA256_WINDOWS_X64="${CI_DEFAULT_GITLEAKS_SHA256_WINDOWS_X64:-d29144deff3a68aa93ced33dddf84b7fdc26070add4aa0f4513094c8332afc4e}"

# -- foxguard (static analysis in ci_security.sh) --
# Not an image: a release binary that `ci_security.sh --install-foxguard`
# downloads and checks against these SHA-256 values, copied from the release's
# checksums.txt when the version was pinned. A binary that does not match is
# refused. Bump the version and every checksum together.
CI_DEFAULT_FOXGUARD_VERSION="${CI_DEFAULT_FOXGUARD_VERSION:-0.14.2}"
CI_DEFAULT_FOXGUARD_SHA256_LINUX_X86_64="${CI_DEFAULT_FOXGUARD_SHA256_LINUX_X86_64:-6996b73f5bd60eaa173908e585808a4df63595e09be34b1d7a5a70457a0ebec8}"
CI_DEFAULT_FOXGUARD_SHA256_LINUX_AARCH64="${CI_DEFAULT_FOXGUARD_SHA256_LINUX_AARCH64:-db6df4e455740488efef3be01df2217f825e0878ff1e4288e945db2133cabb7c}"
CI_DEFAULT_FOXGUARD_SHA256_MACOS_X86_64="${CI_DEFAULT_FOXGUARD_SHA256_MACOS_X86_64:-9ca2576794fdf9bcdece6c034e4bc8f83d84eef6a66f53ed0ef1d108a9bf4104}"
CI_DEFAULT_FOXGUARD_SHA256_MACOS_AARCH64="${CI_DEFAULT_FOXGUARD_SHA256_MACOS_AARCH64:-d81086ad96f46e07c863f33b64be1c5e14013d92f8e3344c6f17a23d8f34772f}"
CI_DEFAULT_FOXGUARD_SHA256_WINDOWS_X86_64="${CI_DEFAULT_FOXGUARD_SHA256_WINDOWS_X86_64:-83b1512b6e22463055cf45d16620578ac41f02a090f912069d9d4223ae517949}"

# -- actionlint (workflow lint in scripts/lint_actionlint.sh) --
# A release archive, checked against these SHA-256 values from the release's
# actionlint_<version>_checksums.txt. One that does not match is refused and
# nothing is unpacked. Bump the version and every checksum together.
CI_DEFAULT_ACTIONLINT_VERSION="${CI_DEFAULT_ACTIONLINT_VERSION:-1.7.12}"
CI_DEFAULT_ACTIONLINT_SHA256_LINUX_AMD64="${CI_DEFAULT_ACTIONLINT_SHA256_LINUX_AMD64:-8aca8db96f1b94770f1b0d72b6dddcb1ebb8123cb3712530b08cc387b349a3d8}"
CI_DEFAULT_ACTIONLINT_SHA256_LINUX_ARM64="${CI_DEFAULT_ACTIONLINT_SHA256_LINUX_ARM64:-325e971b6ba9bfa504672e29be93c24981eeb1c07576d730e9f7c8805afff0c6}"
CI_DEFAULT_ACTIONLINT_SHA256_DARWIN_AMD64="${CI_DEFAULT_ACTIONLINT_SHA256_DARWIN_AMD64:-5b44c3bc2255115c9b69e30efc0fecdf498fdb63c5d58e17084fd5f16324c644}"
CI_DEFAULT_ACTIONLINT_SHA256_DARWIN_ARM64="${CI_DEFAULT_ACTIONLINT_SHA256_DARWIN_ARM64:-aba9ced2dee8d27fecca3dc7feb1a7f9a52caefa1eb46f3271ea66b6e0e6953f}"

# -- Ollama (lib/ollama_install.sh) --
# The release archive ollama_install downloads, and the SHA-256 of each, copied
# from the release's sha256sum.txt when the version was pinned
# (https://github.com/ollama/ollama/releases/tag/v0.40.0). An archive that does
# not match is refused and nothing is unpacked. Bump the version and every
# checksum together.
CI_DEFAULT_OLLAMA_VERSION="${CI_DEFAULT_OLLAMA_VERSION:-0.40.0}"
CI_DEFAULT_OLLAMA_SHA256_LINUX_AMD64="${CI_DEFAULT_OLLAMA_SHA256_LINUX_AMD64:-c94aa4156b3d13e64ebc2efe5ea53f015384c882be776e6695cfb37fb180d5ad}"
CI_DEFAULT_OLLAMA_SHA256_LINUX_ARM64="${CI_DEFAULT_OLLAMA_SHA256_LINUX_ARM64:-4d27cb1d8f46176a3c0ce10aea2a16e4ad73dfe1599f2ed13468f29e5b8aba0d}"
CI_DEFAULT_OLLAMA_SHA256_DARWIN="${CI_DEFAULT_OLLAMA_SHA256_DARWIN:-b490b4925a95c5f3dfcd889e566cf3dcd727848d59057fb00b03f1d6630326dc}"
CI_DEFAULT_OLLAMA_SHA256_WINDOWS_AMD64="${CI_DEFAULT_OLLAMA_SHA256_WINDOWS_AMD64:-3623e256762ca89bd6fa99b0cc4106401919ce9df926411673e632e3ea287bb5}"
CI_DEFAULT_OLLAMA_SHA256_WINDOWS_ARM64="${CI_DEFAULT_OLLAMA_SHA256_WINDOWS_ARM64:-18eec8eeb6a1193b998b09c9aed2668b1b360663edf31ccf061c07a09f7bcb25}"

# -- Wrangler (Cloudflare deploys) --
# Not an image: this is the version `lib/cloudflare.sh` hands to `npx` when a
# project has no wrangler of its own. A project with a lockfile gets the version
# it was tested against instead, which is always the better answer -- this is
# the floor for projects that have none.
CI_DEFAULT_WRANGLER_VERSION="${CI_DEFAULT_WRANGLER_VERSION:-4.42.0}"
