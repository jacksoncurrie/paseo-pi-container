# syntax=docker/dockerfile:1
# Paseo daemon + pi coding agent. Extends the official Paseo image.
#
# The base image runs the daemon (and everything it launches) as the non-root
# user `paseo` (uid/gid 1000) through a root entrypoint that does first-run
# volume setup and then drops privileges. This image MUST therefore also end
# as root -- see docker/README.md in getpaseo/paseo and the entrypoint below.

ARG PASEO_VERSION=v0.22.4
FROM ghcr.io/getpaseo/paseo:${PASEO_VERSION}

USER root

# glab: Paseo drives GitLab (MR list, checkout-pr, checks) by shelling out to
# it, and only trusts a self-hosted host once `glab auth status` knows it.
# Debian trixie ships glab for amd64 + arm64, so no pinned tarball per arch.
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends glab; \
    rm -rf /var/lib/apt/lists/*

# pi coding agent. The old @mariozechner scope is deprecated with unpatched
# advisories; the binary is still `pi`.
ARG PI_VERSION=1.12.0
RUN set -eux; \
    npm install -g "@earendil-works/pi-coding-agent@${PI_VERSION}"; \
    npm cache clean --force; \
    pi --version

# Optional internal / self-signed CA. Put the PEM in ./ca/ and build with
#   --build-arg CA_CERT_FILE=your-ca.crt
# It is installed into the OS trust store, which git and glab (Go) read.
# Node does not read the OS store: point NODE_EXTRA_CA_CERTS at
# /usr/local/share/ca-certificates/internal-ca.crt in pi.env.
ARG CA_CERT_FILE=
COPY ca/ /tmp/ca/
RUN set -eux; \
    if [ -n "${CA_CERT_FILE}" ]; then \
      test -s "/tmp/ca/${CA_CERT_FILE}"; \
      install -m 0644 "/tmp/ca/${CA_CERT_FILE}" /usr/local/share/ca-certificates/internal-ca.crt; \
      update-ca-certificates; \
    fi; \
    rm -rf /tmp/ca

# Deliberately still root: the base entrypoint needs root for first-run
# volume setup, then execs gosu paseo.
USER root
